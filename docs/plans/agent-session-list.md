# 에이전트 세션 도크 구현 계획 (§2.1.4 · §6)

> **2026-12-25**: macOS 는 이 도크 화면을 지우고 [「이전 대화」 창](../agent-session-list.md)으로 바꿨다. 남은 뜻은 Windows 도크와 중립 컴포넌트의 계약이고, macOS·AppKit 을 말하는 문장은 기록이다.

## 로컬 실제 기록의 GUI 재검증

원격 SSH 이력은 v1 비목표로 유지한다. 격리된 HOME의 실제 Codex 읽기 전용 턴으로
생성한 JSONL을 원본 신원 그대로 local archive에 제공해 목록·loading·ready detail을
제품 AppKit pointer 경로와 Metal frame으로 확인한다. 별도의 cold process에서 같은
파일을 다시 스캔해 같은 session의 한 행만 표시되는지 확인하며, 이전 UI 선택이 영속된다고
가정하지 않는다. resume 검증에는 계정에 접속하지 않는 argv 판정자를 사용하고 실제
provider-native resume 성공과 구분한다. 기존 fixture 기반 stale source·선택 재개방·snapshot
교체·scroll anchor·키보드 action 검증을 함께 실행한다. 실제 transcript 원문·화면·빌드는
저장소 밖에 보존하며, fixture 통과를 실제 provider 기록의 표시 성공으로 대체하지 않는다.

2026-10-18 준비 중 실제 Codex 0.163.0 JSONL에서 목록 parser의 메시지 수가 0인 결함을
재현했다. `item_completed`의 typed UserMessage/AgentMessage를 기존 목록 신호로 읽도록
수정하고 CommandExecution·Reasoning·item_started·빈/잘못된 item 및 response-item 주입은
제외했다. 실제 파일과 목록/상세 회귀 65개를 Debug·ReleaseFast에서 확인했다. 새 형식 누락,
구형 호환 제거, command 출력 허용, reasoning 허용, 미완료 메시지 허용의 다섯 변이는
각각 컴파일 성공 후 테스트가 거부했다. 잠금 해제 후 실제 원본 JSONL 한 개를 격리 HOME에
제공해 두 cold AppKit 프로세스에서 목록 한 행·메시지 3개·loading/ready 상세·실제 최종
응답을 Metal frame으로 확인했다. 확장은 기존 terminal을 바꾸지 않았고 명시 resume는
해당 session·권한·모델의 exact argv 판정자로 검증했다(실제 provider resume는 실행하지 않음).
기존 합성 AppKit 묶음도 최종 16개 시나리오와 PNG 9개를 통과했다. 최초 GUI launcher의
startup timeout과 첫 직접 묶음의 폰트/배율 단계 미시작 기록은 실패 증거로 보존했다.
두 증상의 원인은 아래 조사에서 분리해 확인했다.

### 초기 실행 실패 조사

GUI launcher의 정지는 테스트 HOME을 Documents 아래에 놓아 생긴 macOS TCC 응답 대기였다.
최초 실패 PID의 시스템 로그에 `SystemPolicyDocumentsFolder` prompt가 남았고, 관측용
앱으로 재현한 같은 정지의 메인 스택은 `prepareNewHookLogProfile` →
`agent_log_record.openDirectory` → `openat`였다. 동일 서명 관측 앱의 HOME·staged bundle·
출력·cwd를 `/tmp`로 옮긴 대조군은 권한 변경 없이 목록·상세·명시 action 검증까지 완료했다.
앞서 보인 `launch_failed`만으로 이 대기의 원인을 판정할 수는 없다.

직접 실행의 조기 종료는 시작 실패가 아니라 PPM 저장 실패 뒤 renderer의 `exit(1)`이었다.
원본 로그에 `PPM 쓰기 실패`와 같은 PID의 exit가 연속 기록됐고, 3840×2400 PPM은
필요한 27,648,017바이트 중 19,677,184바이트만 남았다. 최초 PPM 오류의 errno 자체는
기록되지 않았지만 당시 APFS 시스템 로그에 ENOSPC가 확인됐다. 전역 디스크를 채우지 않고
별도 소용량 이미지 볼륨에서 같은 PPM writer를 실행해 errno=28과 부분 파일을 재현했고,
그 볼륨의 공간을 복구한 대조군은 같은 픽셀 입력을 전체 크기로 기록했다.

두 원인을 앱 상태·재접속 결함으로 묶어 처리하지 않는다. 향후 GUI 하네스는 private HOME·
출력을 보호 폴더 밖에 두고 shell 측에서 증거를 반출하며, 캡처 I/O 실패의 OS 오류를 보존해
`not_started` 요약만 보고 시작 실패로 오인하지 않게 해야 한다. 이번 조사는 제품 정책이나
TCC 설정을 바꾸지 않았으며 원본 로그·스택·원인별 대조군은 저장소 밖에 보존했다.

### 검증 환경·캡처 진단 보완

구현: archive smoke의 private HOME·번들·cwd·summary·캡처를 `/tmp`의 실행별
디렉터리에 두고 종료 후 부모 shell이 기존 `zig-out/maru-agent-session-archive-smoke`로
증거를 반출한다. GUI 실행은 같은 격리 경로를 쓰는 opt-in으로 제공하며 서명과 TCC 설정을
바꾸지 않는다. 실패 시에도 로그·부분 캡처를 보존하고 실패 상태를 성공으로 바꾸지 않는다.
공유 PPM writer는 최초 실패 단계와 OS 오류를 보존한다. 정상 RGB·stride 대조와
open/header/pixels/close 실패, 용량 부족 및 하네스 실패 반출을 적대적으로 검증한다.
native·controlled-child 판정과 최초 오류/close 실패/캡처 오류/private HOME 음성 대조를
통과했다. 별도 소용량 볼륨은 `stage=pixels errno=28`로 실패하고 공간 복구 뒤 전체 PPM을
기록했다. 당시 화면 잠금으로 남아 있던 로컬 GUI launcher 검증도 아래와 같이 마쳤다.
CI의 `capture_list` 실패에서 앱의 기존 artifact allowlist가 `zig-out/maru-agent-session-archive-smoke`
접미사를 요구하는 것을 확인했다. 임시 루트 안에서도 이 접미사와 HOME의 직접 부모 관계를
유지하며, AF_UNIX host root는 짧은 별도 sibling으로 둔다. 경로 회귀 판정에 이 관계와
socket 길이를 추가했다. 같은 CI가 드러낸 CR6c·CR6e 실행 파일 root의 Zig 0.17 호환 모듈
누락은 기존 공유 build helper를 두 root에 연결해 수정하고 namespace boundary에서 고정한다.
후속 AppKit CI는 통과했다. 남은 AppSession aggregate의 RPMW4는
`NondeterministicMemoryUsage`로 실패했다. 조사 중 main에 worker/caller allocator 정산의
동기화와 가변 할당 횟수를 처리하는 OOM sweep 수정이 반영됐다. main으로 리베이스해
그 수정을 유지했으며 editor fixture는 중복 변경하지 않았다. 최종 CI에서 AppSession
aggregate·macOS-only·AppKit 잡까지 통과한 뒤 PR #4507을 머지했다.


### 검색 입력·IME 실제 호스트 검증

완료(2026-10-19): 검색창 click과 도크 소유권이 있는 상태의 `/`를 실제 NSView 이벤트로 확인했다.
검색 owner의 marked text는 필터를 바꾸지 않고 commit만 query와 필터를 바꿔야 한다.
도크를 떠나면 조합은 원래 검색어에 확정되고, 그 다음 입력은 terminal로 돌아가야 한다.
firstResponder와 published search rect 안의 native caret anchor를 함께 검사한다.

검증 도구는 private 소스 사본에 읽기 전용 probe와 opt-in driver만 붙인다. 제품 입력
라우팅·배포 ABI·권한 설정은 바꾸지 않는다. callback 경로를 직접 호출하는 결정적 검증과
실제 두벌식 HID → TSM → 후보창 검증을 분리한다. 후자는 실제 후보창의 새 window·서명·
픽셀/OCR·anchor 대조가 필요하며 synthetic marked text나 caret rect만으로 통과시키지 않는다.
기존 input-source 소유권/복원 정책과 후보창 판정자를 재사용하고, private HOME·번들·출력은
보호 폴더 밖에 둔다. 실패 로그와 단계별 상태는 유지하며, 구현 결함은 재현 후 수정한다.
음성 대조는 search focus 누락·preedit 필터 오염·PTY 누출·caret fallback·blur 뒤 검색 잔류를
각각 거부하고 정상 입력/터미널 복귀 대조도 함께 통과해야 한다.
첫 callback AppKit 실행에서 검색창 아래로 caret가 8px 벗어나는 것을 재현했다.
세로 중앙 정렬의 나눗셈 괄호 위치를 수정하고, published rect 안의 위·아래 여백이
균형을 이루는지를 배율·홀짝 높이 대조로 고정한다.
수정 후 callback 실행은 이 anchor와 조합/확정을 통과했지만, Escape 뒤 도크 소유 `/`가
검색을 열지 않고 PTY로 전달되는 결함을 재현했다. AppKit의 `insertText` 확정이 일반
키 분기를 우회하는 것이 원인이다. 조합이 없는 단일 `/` key transaction에 한해
도크 소유 여부를 확인하고 기존 키 action으로 전달한다. 터미널 소유 `/`는 실제
IME transaction 대조에서 계속 PTY로 전달되어야 한다.
callback AppKit 검증은 검색 클릭·조합·확정·`/` 재진입·blur 확정·터미널 복귀까지 통과했다.
독립 판정자는 텍스트뿐 아니라 각 단계의 firstResponder·검색 owner·AppKit marked 상태와
확정 후 비어 있는 preedit를 함께 검사한다. 실제 OS 후보창은 이 결과로 대체하지 않는다.


### 로컬 GUI launcher 검증

완료(2026-10-18): main `9d0db0a03`을 Zig 0.17.0으로 새로 빌드한 동일 서명 앱으로
`MARU_AGENT_SESSION_ARCHIVE_GUI=1` 전체 묶음을 실행했다. 실행마다 private HOME과
launchd job을 새로 만들고 실제 LaunchServices `open -n -W`로 cold AppKit 프로세스를
띄웠다. 앱과 CLI 해시가 바뀌지 않은 상태에서 16개 시나리오를 5회 통과했다.

목록·loading/ready/stale Metal 캡처, 교체된 로그의 action 차단, terminal 불변,
정렬 왕복, 펼친 카드의 스크롤 앵커와 14·24pt × 1·2배 geometry를 확인했다.
Documents 접근 대기나 PPM 저장 실패는 재현되지 않았으며, 캡처는 부모 shell의 기존
artifact 경로로 반출됐다. ready/stale 및 큰 폰트 PNG는 직접 열어 확인했다.
종료 후 80개 GUI job과 앱 PID를 다시 조회했고, 남은 검증용 job·앱·private root는 없었다.

요약·로그·45개 PNG와 바이너리 해시/정리 판정은 저장소 밖
`maru-archive-gui-validation-20261018/result.json` 및 실행별 디렉터리에 보존했다.
이미지는 저장소에 커밋하지 않는다. provider-native resume나 실제 Finder 열기는 이 검사의
범위 밖이며 기존 synthetic transcript와 fake provider exact-argv 판정을 사용한다.


B1-button 이관 순서와 AS3·AS4 슬라이스의 구현 순서·완료 조건이다. 계약은 [에이전트 세션 기록 도크](../agent-session-list.md)와 그 절별 소유 문서가 가진다.

> **절 번호는 파일을 넘어 이어진다.** 본문이 `§2.1.3`처럼 절만 가리키면 아래에서 소유 파일을 찾는다 — §1~§2·§2.3·§3~§5·§7~§8 [agent-session-list.md](../agent-session-list.md) · §2.1~§2.1.3 [카드 레이아웃](../agent-session-list-layout.md) · §2.2 [선택·확장·geometry](../agent-session-list-interaction.md) · §2.1.4·§6 이 문서

#### 2.1.4 B1-button 이관 순서

기존 action은 등록 SVG icon과 한글 label을 한 terminal-cell run으로 합쳐 `wide_icons=true`로 낮췄다.
그 결과 icon이 아닌 label까지 CoreText worker를 우회해 CJK advance·ellipsis·line box를 잃었다. B1-button은
이 결합을 다음 순서로 해체한다.

1. **B1-button-a (완료)** — component는 icon과 label을 별도 semantic draw op로 낸다. icon은 기존
   등록 SVG glyph path를 유지하고, label은 `wide_icons=false`인 measured system-text artifact로만 shape한다.
   action rect 안의 보수적 icon-slot·gap 예약은 그대로 두며, label의 CJK ellipsis와 vertical line box는
   platform artifact가 결정한다. 이 단계는 label이 terminal cell/fallback font 폭으로 다시 lower되는 회귀를
   막는 데 목적이 있고, 전체 icon+label group의 수평 중심이 final-pixel이라는 주장은 하지 않는다.
2. **B1-button-b (완료)** — component는 button border box에서 양쪽 content inset만 선언하고, platform
   text request에는 `center-in-content` 또는 `leading-icon-group` 정책을 함께 싣는다. worker는 같은
   immutable result에서 (a) native primary/fallback shaping 뒤의 실제 label advance, (b) truncation 뒤 label의
   final-pixel origin, (c) registered SVG icon의 optical box·gap·final-pixel origin을 산출한다. main actor는
   font identity를 renderer record로 resolve할 뿐 CoreText를 다시 부르지 않으며, SVG record는 `glyph_id=0`
   합성 경로와 동일 shared atlas를 통해 그 placement를 소비한다. 그때만 group의 수평/수직 중심과 overflow clip을
   실제 measured content rect로 완료 처리한다. `leading-icon-group`의 icon extent와 gap은 `ButtonMetrics`
   logical spacing과 current backing scale에서 정해지며 terminal cell height·사용자 terminal font는 입력이 아니다. 매 frame
   main actor CoreText 호출, font별 nudge, cell-column으로 worker 결과를 역산하는 구현은 금지한다.

   - `leading-icon-group`은 `content_width - icon_extent - gap`을 label의 최대 width로 넘긴다. worker가 만든
     ellipsis의 advance를 다시 읽어 `icon + gap + label` 전체를 content rect의 정확한 가운데에 놓는다. label이
     비어 있거나 shape에 실패하면 icon-only action을 추측해 활성화하지 않고 해당 artifact를 publish하지 않는다.
   - `center-in-content`는 leading icon 없는 action에 쓰며, 동일하게 measured label advance 하나만으로 수평
     중심을 결정한다. pointer/key hit box와 disabled state는 변하지 않는다.
   - artifact의 icon record는 ordinary CoreText glyph인 척하지 않는다. 등록 codepoint, mono foreground, 목표
     raster extent, final placement만 전달하며, renderer의 registered-SVG coverage gate가 이를 검증한다.

- `SessionDockLayout`이 header, scope, search, scroll-area, group header,
  card, scrollbar의 pixel rect를 **한 번만** 계산한다. `view`, pointer
  hit-test, virtualized visible-row 범위, keyboard scroll이 이 결과를 함께
  소비한다. 그러므로 카드가 보이는 곳과 클릭 영역, scroll origin은 서로 다른
  행/문자열 계산으로 갈라질 수 없다. fixed chrome과 scroll-area는 같은 bounded content rect를
  공유하고, group disclosure만 그 안의 8pt local slot을 쓴다. 그러므로 `tmp` 같은 workspace group의
  chevron은 root padding을 다시 더한 위치가 아니라 shared content edge 기준 local slot의 가운데에 놓이고,
  header의 `로컬`/refresh utility와도 서로 다른 baseline·hit rect를 공유하지 않는다.
- virtualization의 세로 평행이동은 scroll-area **subtree 전체**에 적용한다. expanded card는 header/detail/action을
  가진 container이므로, 직계 자식만 옮기면 펼쳐진 detail이 스크롤 전 y에 남아 지나간 카드 위에 겹쳐 그려지고
  그 action의 hit rect도 보이는 곳과 어긋난다. 각 entry는 평행이동한 자기 clip을 이미 평행이동한 부모 clip과
  다시 교차해, paint·clip·hit-test가 계속 같은 completed tree 하나만 소비하게 한다.
- **목록 아이템은 viewport에 맞춰 축소되지 않는다.** scroll-area는 `fill` container이고 아이템은 그 flex 자식이라,
  총합이 viewport를 넘으면 일반 flex 규칙은 자식을 균등 축소한다. 그런데 virtualization은 마지막 아이템이 항상
  viewport를 넘도록 창을 잡으므로 그 축소가 상시 상태가 되고, published rect가 `DockMetrics`와 갈라진다. 그러면
  scroll projection과 view의 텍스트 offset(둘 다 축소 전 metric을 읽는다)이 보이는 위치와 어긋나고, 축소된 action
  rect 안에서는 label line box가 들어가지 못해 버튼이 배경만 남은 빈 상자가 된다. 스크롤 목록은 넘치면 **잘려야**
  하고 줄어들어서는 안 된다.
- **클리핑은 emit 시점 판정이 아니라 backend의 픽셀 연산이다.** component는 자기 op이 스크롤 영역에 속하는지만
  표시하고, 뷰포트 사각형은 backend가 프레임마다 published tree에서 읽어 GPU 경로로 넘긴다. text는 glyph quad를
  뷰포트와 교차시키며 잘린 비율만큼 atlas UV를 함께 좁혀 **픽셀 단위로** 자르므로, 반쯤 걸친 카드·그룹의 글자도
  잘린 그대로 보인다. component가 "이 줄이 clip 안에 통째로 들어가는가"를 미리 판정해 통째로 버리는 방식은
  금지한다 — 1px만 벗어나도 그 줄 전체가 사라지고, 판정 기준이 카드(줄 단위)와 그룹(행 단위)처럼 갈라지면 어느
  한쪽만 고정 chrome 위로 새는 결함이 생긴다. 카드/버튼 배경 quad는 generic paint가 이미 같은 published clip과
  교차시키며, component가 직접 만드는 장식 quad(그룹 count pill 등)도 같은 규율을 따른다.
- `SessionDockHeader`는 title, displayed/recent count, host SVG와 `로컬`
  provenance, **정렬 토글**, refresh affordance만 소유한다. host+label은 72pt box 안에서 실제 glyph
  advance로 함께 중앙 정렬하고, 정렬 토글은 refresh 앞의 trailing group에 놓아 두 control이 같은
  logical safe inset 안에서 오른쪽으로 정렬된다. refresh는 그 오른쪽 12pt gap 뒤의 24pt trailing slot에 둔다. refresh가 실행 중이면 같은 위치의
  control은 muted·disabled registered refresh SVG로 바뀌며 다시 누른다고 worker를 더 만들지 않는다. 현재
  Chrome component에는 SVG transform/rotation 계약이 없으므로 terminal Unicode clock을 대체 spinner로
  쓰지 않는다. 그것은 1-cell ink라 클릭 순간 control이 작아 보이는 회귀를 만든다. refresh는
  group body가 아니고 항상 고정 chrome이다. idle/busy 모두 같은 registered SVG와 trailing slot을 유지하며,
  header 오른쪽 외곽이 아니라 20pt logical safe inset 안에 정렬해
  fallback font 또는 icon ink가 rounded-card clip에 닿지 않게 한다. Header의 bottom divider는 카드
  외곽선이 아니라 fixed chrome과 아래 control을 구분하는 1px rule이다. provider·원격 source 선택기 같은
  별도 filter control은 v1에 추가하지 않는다.
- Header refresh와 search affordance는 일반 Unicode/fallback font glyph를 쓰지 않고 등록된
  SVG coverage icon을 쓴다. idle refresh는 `surface_fg`, disabled busy refresh는 `muted_fg`라서
  theme accent가 어두운 경우에도 utility icon의 대비가 사라지지 않는다. idle refresh와 group
  expand/collapse affordance는 `icon_in_rect`의 명시 logical slot으로만 lower한다. 즉 terminal
  cell origin·glyph baseline·source viewBox ink가 아니라 component가 소유한 24pt slot의 정확한
  중심이 최종 SVG 위치를 결정한다. icon의 코드포인트·slot·hit rect는 component가 함께 소유하며,
  raw provider 문자열에는 `wide_icons`를 절대 적용하지 않는다.
- 한 줄 control(`작업공간`/`프로젝트`/`전체`, search, group)은 completed rect의 정확한 세로 중앙에
  그 role의 line box를 놓고, 두 줄 header는 **heading/supporting role의 실제 line-height 합**으로 만든
  전체 stack을 rect 중앙에 놓는다. virtualized card는 partial clip에서 보이는 line을 없애지 않도록 기존
  top-origin line stack을 유지한다. paint·clip·hit-test는 계속 같은 completed tree만 소비하며,
  font의 ink/baseline 보정은 `TextLayoutArtifact`가 맡는다. 따라서 이 slice는 font advance를 추측해
  개별 label을 nudge하지 않는다.
- AS4-f-b 뒤 기본 목록의 `SessionCard`는 title·summary·metadata **3행**을 유지하는 full-width divider
  목록이다. 각 행의 높이·내부 inset·행 사이 규칙은 Chrome type/spacing token으로 정하며, 반복된 외곽
  card나 카드별 임의 margin으로 목록을 성기게 만들지 않는다. 요약을 임의로 여러 줄로 reflow하거나
  card마다 가변 높이를 만드는 변경은 아니다. scroll projection·paint·clip·hit-test는 같은 `DockMetrics`를
  읽으므로 밀도 변경 뒤에도 보이는 위치와 눌리는 위치가 갈라지지 않는다.
- `SegmentedScopeControl`은 세 개의 동일 폭 segment와 selected/disabled/focused
  state를 각각 그린다. pipe-separated text label이나 group처럼 보이는 제목줄로
  대체하지 않는다. `SessionSearchField`는 search icon, placeholder, query,
  focus ring/caret를 별도 surface로 그린다. 검색은 이미 publish된 snapshot을
  필터할 뿐 worker를 시작하지 않는다.
- `SessionDockScrollArea`만 목록을 scroll한다. header/scope/search는 scroll과
  무관하게 상단에 남고, workspace group만 독립적으로 접힌다. `CollapsibleWorkspaceGroup`
  header는 chevron·이름·count와 full-width hit target을 가지며, selected
  scope가 아니라 각 group의 collapse state만 바꾼다.
- scroll-area는 목록이 **실제로 넘칠 때만** 우측에 scrollbar를 낸다. 스크롤 컨테이너의 일반 계약
  (발행 위치와 clip, thumb 비율·최소 높이·색, track/thumb의 drag 선언, tick이 소비 지점이라는 것)은
  [ScrollArea](../scroll-area.md)가 단일 출처다. 도크에 고유한 것은 둘뿐이다: 스크롤바는 도크의 20pt
  root inset **여백 안**에 놓여 카드·버튼과 겹치지 않으며(나타나고 사라져도 목록 폭이 reflow하지 않는다),
  그 기하는 published `content` rect에서 유도해 두 번째 기하 출처를 만들지 않는다.
- 우측 도크는 하나이며 outer divider의 수동 폭도 모든 뷰가 공유한다. 다만 workspace에
  저장된 `dock.size == 0`은 **자동 폭** sentinel이므로, `agent_sessions`는 제목·세그먼트·검색·카드
  metadata가 같은 줄에서 읽히고 긴 한글 제목도 불필요하게 잘리지 않는 기본 **640pt**를 사용한다. `explorer`와 `source_control`의 자동 폭은
  기존 **180pt**를 유지한다. 사용자가 divider를 드래그해 0이 아닌 값을 저장하면 view 전환은 그 값을
  바꾸거나 640pt를 다시 저장하지 않는다. 작은 창에서는 공통 terminal floor와 outer-divider clamp가
  최종 폭을 결정한다. 자동 폭이 다른 view로 전환되면 같은 input event에서 모든 terminal pane grid와
  active pane rect를 재계산한다. 즉 별도 세션 도크·뷰별 영속 폭을 만들지 않고, 자동 상태에서만
  consumer의 가독성 요구를 반영한다.
- `SessionCard`는 `provider badge`, title, summary, metadata라는 **명시적
  slot**을 가진다. title/provider를 같은 raw text run으로, 또는 전체 카드를
  terminal guidance 문자열로 만들지 않는다. 선택/hover/focus background는 카드
  rect 전체에 적용하고 provider badge에는 provider를 나타내는 색 이외의 명령
  의미를 부여하지 않는다. summary와 metadata는 overflow에서 line clamp/ellipsis만
  허용하며 다른 카드나 카드 hit target으로 넘치지 않는다.
- initial scan은 `SessionDockLoadingState`로 header spinner와 3-line skeleton
  cards를 보인다. 완료 snapshot이 하나라도 있으면 같은 loading state가 header
  spinner와 작은 진행 문구만 덧그리며 **기존 cards·선택·scroll을 유지**한다.
  spinner는 이미 frame loop가 제공하는 animation phase만 읽고 I/O·parse·worker
  wait를 하지 않는다. empty·partial·error는 skeleton을 완료 목록처럼 보이게
  하지 않고 각각의 truthful notice를 scroll-area 안에 낸다.

`ExpandedSessionCard`는 선택한 카드 **하나만** 우측 도크 목록 안에서 여는 Metal GPU
inline disclosure다. card click/Enter는 새 archive tab이나 terminal surface를 만들지 않고
같은 stable identity를 다시 누르면 닫는다. 이것도 terminal에 ANSI guidance를 write하는 방식이
아니라 같은 Metal component/layout/lowering 경로를 쓴다.

```text
┌ SessionDockScrollArea ─────────────────────────────────────────┐
│ ⌄ selected session title                                  […] │
│   provider · model · relative age                                │
│   ┌ ExpandedSessionCard ──────────────────────────────────────┐ │
│   │ 최근 대화 (선택된 세션만)                                  │ │
│   │ [사용자/에이전트] 안전하게 정규화한 최근 turn 최대 3개     │ │
│   │ 도구/권한 관련 기록 n건 (payload 원문 없음)                │ │
│   ├ actions ─────────────────────────────────────────────────┤ │
│   │ [▶ 터미널에서 이어하기] [로그 보기]                        │ │
│   │ [열린 세션으로 이동] (exact live identity가 있을 때만)     │ │
│   └───────────────────────────────────────────────────────────┘ │
│ ⌄ ordinary session title                                   […] │
└─────────────────────────────────────────────────────────────────┘
```

- inline expansion은 `closed/loading/stale/unavailable/ready` state를 자체적으로 표현한다.
  `closed`는 기본 세 줄 행이며, 다른 card를 열면 이전 identity는 atomically `closed`가 된다.
  loading은 Metal-rendered spinner와 skeleton turn으로, stale/unavailable은 이유와
  disabled action으로 보인다. 이전 안전한 detail을 다른 identity에 재사용하지
  않는다.
- ready expansion은 bounded detail worker가 만든 최근 turn과 `도구/권한 관련 기록
  n건`만 보여 준다. 권한·도구 payload, 환경 변수, 명령 출력, raw JSONL은
  expansion·tooltip·trace 어느 곳에도 표시하지 않는다. `로그 보기`는 source reveal만
  하며, `터미널에서 이어하기`는 exact
  argv 새 local Term을 즉시 연다. action 앞에는 기존 Chrome 합성 벡터 아이콘을 **명시적으로 opt-in한 2-cell slot**으로 써,
  terminal font의 작은 Unicode 기호에 의존하지 않는다. 하나의 detail card 안에서 논리적으로 개행된
  text line은 cell height의 1/4(최소 3px) 여백을 둬 제목·role·본문이 붙어 보이지
  않으며, 그 여백은 expansion height/clip과 함께 계산한다. 별도의 raw transcript, 실행 전 preview, 자동
  resume, `새 세션에서 계속` action은 이 계약 밖이다.
- exact provider/session identity의 live Term을 다시 검증했을 때만 `열린 세션으로
  이동` 보조 action을 expansion action row에 추가한다. 이 action의 존재 여부가 card 순서,
  archive 후보, resume/reveal identity를 바꾸지 않으며, path·mtime 유사성만으로
  버튼을 보이게 하지 않는다.
- `SessionDockHeader`, `SegmentedScopeControl`, `SessionSearchField`,
  `CollapsibleWorkspaceGroup`, `SessionCard`, `SessionDockScrollArea`,
  `ExpandedSessionCard`는 각각 props/state/layout/view/hit-test/action을
  노출하는 Metal UI primitive다. component는 `AppSession`, provider file, PTY,
  `NativeMetalCell`을 import하지 않는다. host가 stable archive identity를 action에
  붙이고 backend만 semantic draw를 glyph/cell/GPU primitive로 lower한다.

## 6. 구현 순서와 완료 조건

### AS3-a — SessionDockLayout 첫 제품 surface 단위

AS3의 첫 PR은 목록을 다시 ANSI 문자열로 조립하는 것이 아니라, `src/chrome/components/session_dock.zig`
facade와 그 하위 `session_dock/{types,ids,build,view}.zig`만이 session-dock Chrome component를
소유하게 한다. 파일별 책임은 다음처럼 고정한다.

- `types.zig`는 worker 완료 snapshot에서 이미 안전하게 정규화된 immutable `Props`와 header/scope/search/group/card의
  표시 상태만 받는다. `AppSession`, provider 파일, PTY, CoreText/Metal handle 및 raw JSONL을 import하지 않는다.
- `ids.zig`는 frame-local `UiActionId`와 semantic intent(`refresh`, `scope`, `focus_search`, `toggle_group`, `select_card`)의
  table을 만든다. 카드 intent는 화면 행 번호만 신뢰하지 않고 snapshot generation과 stable archive identity를
  platform으로 돌려준다. 새 snapshot을 publish하기 전 interaction capture를 버리고, platform은 generation/identity가
  일치할 때만 intent를 적용한다.
- `build.zig`는 caller-owned bounded buffer로 fixed header, segmented scope, 독립 search field, scroll clip,
  group, card의 `UiNode`/`UiRectTree`를 한 번 만든다. 같은 tree가 `view`, pointer hit, visible-row window와
  keyboard scroll origin의 유일한 geometry다.
- `view.zig`는 tree와 props만 읽어 background/border/hover/selected/skeleton/spinner의 typed paint와 text
  semantic draw를 낸다. 문자열 폭·한 줄 clip/ellipsis는 `chrome.text_layout`의 기존 단일 출처를 사용하며,
  text node가 layout 밖에서 두 번째 x/y/width를 계산하지 않는다.

이 slice에서 `ui.paint`가 여전히 일반 `UiNode.text`를 GPU glyph로 직접 rasterize하지 않는 한계는
`ChromeDraw.text` bridge로 닫는다. 즉 component `view.zig`가 backing-pixel origin과 clipped run을 가진
semantic text op를 만들고, macOS의 `platform/macos/chrome/chrome_draw_lowering.zig`가 그 run을 **한 번만**
기존 CoreText `DrawList`/atlas 경로로 옮긴다. 같은 adapter는 card quad를 renderer layer 2로 낮춰 text보다 먼저
그린다. 이것은 `app_session.zig`의 `buildDockNoticeDrawList`나 pipe scope 문자열을 재사용하는 legacy direct draw가
아니다. component가 text 내용·rect·tone을 모두 소유하고 platform은 공통 backend lowering만 한다. generic GPU text
shaping은 이후 별도 ML slice이며, 이 bridge의 문자열/geometry contract와 artifact를 깨지 않고 교체해야 한다.

`AppSession`은 완료된 archive projection을 한 frame의 `Props`로 투영하고, component가 돌려준 action table과
`UiRectTree`의 완료 snapshot을 함께 publish한다. pointer는 다음 frame에 tree를 재계산하지 않고 **직전에 실제로
paint한** action table만 선택하며, 새 snapshot publish는 기존 capture를 취소한다. card action은 같은 도크 안의
expanded disclosure를 toggle할 수 있지만 provider 실행은 절대 하지 않는다. refresh/scope/group/selection은 기존
memory-only state만 바꾸며, 검색 keypress/hover/frame은 filesystem I/O, JSONL parse, worker wait를 하지 않는다.
AS3 base slice는 `ExpandedSessionCard` detail 및 resume/reveal action을 포함하지 않는다.
AS4-d가 이 base tree에 disclosure rect와 generation-bound action을 추가한다. 즉 action은 별도
archive-tab tree나 host 좌표 계산으로 재구성하지 않고, expanded card를 포함한 같은 published tree에서만
pointer/shortcut capability를 얻는다.

Lab product capture는 최소한 `empty`, initial `loading`, retained list를 포함한다. Lab은 실제 `SessionDock`
component를 거쳐 card/scope/header/search와 semantic text op를 만들고, 그 op를
`chrome_draw_lowering.buildTextDrawList` → CoreText atlas → 제품 `maru_metal_renderer_draw`로 전달한다. 따라서
480×720 fixed dark PNG/JSON에는 `text_rasterized=true`, glyph cell 수와 readback 성공을 함께 남긴다. 이 artifact는
회색 quad만 있는 fixture가 아니라 카드와 텍스트가 함께 합성된 visual renderer evidence다.

Lab은 제품 Session Dock과 **같은 두 텍스트 경로**를 탄다(2026-08-06 이관). 제품 `AppSession`이 그렇듯
등록 SVG/PUA 아이콘은 셀 draw list(`chrome_draw_lowering.buildIconTextDrawList`)로, 나머지 라벨은
`system_text.Artifact`(`shapeOps` → `shapeFromRecords` → `appendGpuGlyphs`)로 내린다. 두 필터는
`shapesTextOp`(= `!wide_icons`)와 `only_wide_icons = true`로 정확히 상보라 어떤 op도 두 번 그려지거나
빠지지 않는다. 스크롤 뷰포트도 제품과 같은 출처(published tree의 `content` 사각형)를 넘긴다.

그래서 Lab capture는 이제 텍스트의 픽셀 정렬과 **텍스트 클리핑**까지 증거가 된다 — 반쯤 걸친 카드의 글자가
잘린 그대로 캡처된다. 시각 골든(`test-dock-visual-golden`)이 그 계약을 `group-pill-clipped-edge`로 고정한다
(예전에는 Lab이 `chrome_draw_lowering.RichTextArtifact`(셀 격자 + 오프셋, clip 없음)를 써서 글자가 격자로
스냅되고 잘리지도 않았고, 그 때문에 이 case를 넣었다가 제거해야 했다).

이관에서 바뀐 대조의 의미: `richGlyphsMatchArtifact`는 **클리핑 전** 좌표로 본다. `appendGpuGlyphs`가 부분
가시 glyph의 좌표·크기를 잘라내고 완전히 밖인 glyph는 버리므로 캡처용 목록과 placement를 1:1로 맞출 수 없는데,
이 대조가 지키려는 계약("placement가 GPU 좌표로 그대로 옮겨졌는가")은 클립과 직교하기 때문이다. 클립 경로는
골든이 본다.

남는 한계는 pane 합성이다. Lab은 dock을 프레임 원점에 단독으로 그리므로 터미널과의 레이어 순서·pane 오프셋은
보지 않는다.

다만 Lab 입력은 redacted fixture이고 `AppSession`의 실제 archive worker/snapshot publish를 만들지는 않는다. 그러므로
active `agent_sessions` host screenshot E2E와 precise scroll gesture, refresh 중 selection·scroll 보존은
여전히 별도 gate다. component text/ellipsis와 scope width는 pure test로, primary card click은 published tree/action
table을 소비하는 host path로 고정한다.

Lab의 font matrix는 앱 번들의 `ATSApplicationFontsPath` 등록을 우회해서는 안 된다. Lab executable은
독립 실행 파일이므로 단순 `font.family` override만으로 `assets/fonts/`의 번들 face를 증명할 수 없다.
각 번들 family(`JetBrains Mono`, `Jetendard`, `Fira Code`, `Cascadia Code`, `Hack`)는 test-only 등록 seam 또는
실제 app bundle capture를 통해 CoreText가 **요청한 face와 일치한 PostScript font**를 선택했음을 JSON artifact에
기록하고, 같은 retained-list 제품 Metal PNG를 남겨야 한다. family가 없거나 fallback만 선택되면 캡처 성공으로
표시하지 않는다. 이 matrix는 icon color/size와 scope label 세로 중심 visual gate를 함께 검사한다.

### AS3-b — published-tree pointer lifecycle

AS3-a 다음 작은 product slice는 새 hit-test나 archive 행 산술을 추가하지 않고, 직전에 paint한
`UiRectTree`/action table로 `move → down → up` lifecycle을 끝까지 소비한다. `hoverCursor`는 agent-session
tree 영역에서 component-local backing px로 한 번 변환해 `.move`를 dispatch하고, 도크 밖·창 밖 sentinel에서는
동일 dispatch로 stale hover를 지운다. pointer down은 capture/focus만 만들며 provider/archive action을 실행하지
않는다. primary up은 capture가 있으면 도크 밖에서 일어나도 같은 tree의 action id를 한 번만 resolve하고, generation이
일치할 때에만 refresh/scope/search/group/card intent를 적용한다. 그러므로 down 뒤 refresh가 새 snapshot을 publish하면
reconcile이 capture를 취소해 늦은 up이 옛 record를 열 수 없다.

도크 content 안의 drag/up은 terminal selection·PTY mouse reporting으로 새지 않고 component lifecycle에서 소비한다.
이 slice의 test는 hover enter/leave, down이 side effect를 내지 않음, up 1회 action, outside-up capture, snapshot
replace 뒤 stale-up 무효를 고정한다. 카드 중간 픽셀을 보존하는 scroll offset/clip과 refresh 중 scroll·selection E2E는
다음 AS3-c이며, AS3-b가 행 수 기반 scroll을 정밀 스크롤이라고 주장하지 않는다.

### AS3-c — pixel scroll projection과 refresh anchor

AS3-c는 기존 `agent_session_archive_scroll_rows`를 늘리는 보정 PR이 아니다. 도크 목록의 스크롤 권위는
active `ChromeHost` adapter인 `AppSession`이 소유하는 `SessionDockScrollState`의 **backing-pixel `offset_y_px`**
하나로 바꾼다. offset은 목록의 첫 item top을
`SessionDockScrollArea` clip top에서 얼마나 위로 옮겼는지를 뜻하고, 범위는 정확히
`0..max(0, content_height_px - scroll_area_height_px)`다. header·scope·search는 이 좌표계 밖의 fixed chrome이며
어떤 scroll offset에도 이동하지 않는다. retained `offset_y_px`는 항상 integer이며, **wheel ingress에만**
`agent_session_archive_wheel_residue_px`가 fractional backing px를 보관한다. 매 wheel event는 residue에 delta를 더하고
trunc한 integral px만 offset에 적용한 뒤 residue만 남긴다. paint/hit-test에는 같은 integer backing-pixel offset만
publish한다. 이 규칙은 2x Retina에서 0.5pt 입력도 1px 단위로 누적되어 보이되, draw와 hit-test의 subpixel/rounding 결과가
갈라지는 것을 막는다.

`src/chrome/ui/scroll_area.zig`의 pure `project`가 항목 높이 함수(도크는 그룹 헤더·카드·펼친 카드를 구분한다)와 viewport, offset을 받아
다음을 **한 번에** 산출한다: total content height, clamped offset, 첫 partially-visible item index, 그 item의 negative local
origin, visible item range, 각 item의 rect와 content clip. host는 이 결과가 가리키는 item만 `build.zig`에 전달하며 별도의
visual-row→entry, cell-row, fixed-header y 산술을 하지 않는다. `view.zig`, `chrome_draw_lowering`, published
`UiRectTree`, pointer hit-test, scrollbar track/thumb는 이 same projection의 integer rect/clip을 소비한다. 따라서 카드가
clip top에서 반쯤 보이면 그 보이는 반쪽만 draw/hit 가능하고, header 아래로 bleed하거나 다음 card의 action rect가 앞 card를
가로채지 않는다. content height는 item 간 gap만 포함하고 마지막 item 뒤 trailing gap은 넣지 않는다. scrollbar도
`project`의 total/viewport/clamped offset만으로 visual rect를 만들고, thumb drag는 그 rect를 역으로 읽어
같은 offset 좌표계로 돌아온다 — 기하 출처가 둘로 갈리지 않는다. 최대 500개 record와 그에 대응하는 bounded group header의 projection은 O(n) scan 하나이며 frame/hover에는
I/O, worker, JSON parse, allocation을 추가하지 않는다.

Card background와 pointer rect만 clip에 맞추고 텍스트를 넘기면 partial card가 header/search 영역을 침범한다. 현재
CoreText lowering은 semantic text origin을 terminal cell grid로 내리므로 per-glyph scissor를 따로 만들지 않는다. 따라서
vertical partial item의 텍스트는 **원점이 아니라 실제 lowering될 한 cell-height band 전체**가 `effective_clip` 안에 있을
때만 emit한다. 부분적으로 걸친 glyph를 잘라 보이게 하거나, clip 밖 row를 반올림으로 되살리는 것은 금지한다. 이 조건은
component의 `cell_height_px`와 lowering의 같은 floor division을 사용해 card background·text·hit-test의 가시 경계가
어긋나지 않게 한다.

wheel의 owner는 published `SessionDockScrollArea` rect 하나다. `delta_y > 0`(위)는 offset을 줄이고 `< 0`(아래)은
offset을 늘린다. mouse wheel은 기존 line delta를 card 높이 기반의 bounded pixel step으로 변환하고, precise trackpad는
AppKit point delta를 scale로 backing px로 바꾼다. `scroll.multiplier`는 둘에 같이 적용한다. `AppSession`은
terminal·sidebar·notification과 공유하는 `wheel_accum`을 쓰지 않고 dock 전용
`agent_session_archive_wheel_residue_px`를 둔다. 방향 반전, dock leave, snapshot replace, scope/search/group change,
surface deactivate 때 residue를 0으로 비워 이전 owner의 미세 잔여가 첫 반대 scroll을 상쇄하지 않게 한다. target이
scroll-area 밖이면 agent list state는 바꾸지 않고, scroll-area 안이면 clamp로 실제 offset이 변하지 않아도 terminal/PTy에는
절대 전달하지 않는다. horizontal delta, momentum/animation, rubber-band overscroll, scrollbar drag는 이 slice의 비목표다.

`agent_session_list` focus가 search field를 소유하지 않을 때 PageUp/PageDown, Home/End도 같은
`SessionDockScrollState.scrollByPx`/`scrollToBoundary`만 호출한다. page step은 `scroll_area_height_px - one_card_h`로
정해 0/음수 viewport에서는 no-op이고, Home/End는 각각 0/max offset으로 간다. keyboard scroll은 dock 밖이나 search
focus에서 terminal로 새지 않으며 wheel residue를 0으로 비운다. Up/Down의 selection 이동과 선택 card를 viewport에
reveal하는 정책은 기존 focus-owner slice의 계약을 소비할 뿐 이 slice에서 새 semantic selection rule을 만들지 않는다.

refresh는 old completed snapshot을 paint하는 동안 current offset과 selection을 절대 바꾸지 않는다. worker 완료 직전에
`ArchiveScrollAnchor`를 capture한다: 현재 offset에서 **첫 partially-visible card**의 exact archive identity
`{provider, session_id, device, inode}`와 그 card top에 대한 `intra_card_y_px`다. group header는 anchor가 될 수 없고,
첫 보이는 card가 없으면 numeric offset만 보존한다. 새 immutable snapshot과 filtered/collapsed projection이 완료된 뒤에만
selection을 기존 exact identity로 restore하고, 같은 card identity가 새 projection에 있으면
`new_card_top_px + intra_card_y_px`를 새 offset으로 clamp한다. identity가 사라졌거나 group이 접혀 card가 materialize되지
않으면 **추측으로 이웃·path·mtime을 매칭하지 않고** 기존 numeric offset만 새 range에 clamp한다. 이전 목록을 비우지 않는
refresh와 함께 이 restore는 한 main-actor commit에서만 일어나며, new snapshot OOM/retain-previous는 spinner만 끝내고
offset·residue·selection·published tree를 그대로 둔다.

`toggle_group`, scope/search query, active CWD scope change처럼 사용자가 목록 의미를 바꾸는 action은 anchor restore가
아니라 offset=0과 residue=0을 명시적으로 선택한다. 반대로 resize는 old viewport에서 같은 `ArchiveScrollAnchor`를 먼저
capture한 뒤 새 viewport projection에 exact identity가 있으면 restore하고, 없으면 old numeric offset을 새 range로 clamp한다.
새 tree/action mapping이 바뀌면 AS3-b의 reconcile 규칙대로 pointer capture를 취소한다. scroll 자체는 card action을 만들지
않고, scroll 중에는 hover를 current published rect로 재평가한다.

구현 전 pure test는 (1) partial first/last card clip과 half-open hit bounds, (2) 1px offset과 max/cap clamp, (3) precise
delta의 Retina scale·residue·direction reset, (4) fixed header 불변, (5) 500 item bounded visible range, (6) exact
anchor reorder restore와 identity-missing no-guess fallback, (7) retain-previous/OOM의 state byte-for-byte 보존을 고정한다.
제품 test는 scroll-area 안/밖 wheel ownership, scroll 중 PTY mouse/terminal scrollback=0, resize/group/snapshot replace의
capture cancel, same renderer Lab의 `partial-scroll` PNG/JSON(clip과 text rasterized evidence)을 추가한다. active AppKit
host wheel screenshot은 `expanded-scroll-anchor` isolated fixture가 실제 `NSView.scrollWheel`·refresh·새 published generation과
전후 Metal capture로 검증한다.

1. **AS1 — 순수 모델·parser:** provider-neutral record, Claude/Codex streaming parser, trust grade, dedup/title/summary/redaction/filter/sort pure tests. 실제 사용자 log는 fixture로 넣지 않는다.
2. **AS2 — bounded scanner:** no-follow discovery, candidate/file/total caps, cancellation/generation, in-memory identity parse cache, 최신순 bounded worker pool과 완료 snapshot atomic publish, metrics. refresh는 직전 완료 snapshot을 유지하고 새 scan이 끝날 때만 교체한다. main tick filesystem I/O=0·JSON parse=0·worker wait=0을 counter와 source boundary test로 고정한다.
3. **AS3 — 도크 Metal component vertical slice:** `SessionDockLayout`과 header/scope/search/group/card/scroll-area primitive를 순수 props/state/layout/view/hit-test/action으로 만든 뒤 host/backend의 semantic draw → Metal GPU lowering에 연결한다. 기존 direct text draw와 pipe scope label은 이 slice에서 제거한다. layout 공유 test가 view rect=hit rect=visible-row origin을, search keypress I/O=0·row 한 번 클릭 provider 실행=0·main thread JSONL I/O=0을 고정한다. loading spinner는 snapshot 유무별로 skeleton 또는 기존 목록 유지인지도 integration test로 고정한다. **AS3-a는 component→CoreText/Metal card background, AS3-b는 published-tree hover/down/up lifecycle, AS3-c는 pixel scroll projection·refresh identity anchor·partial-scroll Lab artifact와 `expanded-scroll-anchor` active AppKit screenshot E2E를 연결한다.**
4. **AS4 — inline expanded session·explicit actions·제품 gate:** `ExpandedSessionCard`를 `SessionDockScrollArea` 안의 PTY 없는 Metal-rendered component로 연결하고 bounded recent/permission summary, loading/stale identity disable, exact live mapping, source reveal, `터미널에서 이어하기`의 argv-only immediate new-Term activation을 닫는다. 기본/expanded row의 action·clip·scroll anchor는 하나의 completed tree를 소비한다. action label은 각 clickable card 안에서 실제 ellipsis/CJK glyph 폭 기준으로 수평 중앙 정렬한다. resume/log의 click rect와 `⌘↵`/`⌘L` shortcut은 같은 action identity를 소비한다. `열린 세션으로 이동`은 exact live identity가 있을 때만 별도 pointer/Enter action으로 제공한다. macOS fixture E2E는 dock card hover/selection/inline-expand/collapse/scroll, refresh 중 snapshot 보존, detail loading→ready/stale, disabled action, resume/reveal을 확인한다. 실제 provider 계정/개인 이력에 대한 재개는 사용자가 직접 승인한 수동 gate일 뿐 CI 증거가 아니다.

### AS4-c — 실제 AppKit host archive fixture

AS4-a/AS4-b의 component/Lab 및 `AppSession` test만으로는 실제 Swift `NSApplication`의 frame loop,
`MaruMetalTerminalView` 입력 경로와 source-reveal consumer를 증명하지 못한다. 그래서 별도
`mise run macos-agent-session-archive-smoke`는 기존 일반 `macos-app-smoke`에 얹지 않고, 격리 HOME과
synthetic·redacted Codex JSONL을 쓰는 전용 AppKit/CAMetalLayer process로 실행한다. 이 command와
`zig-out/maru-agent-session-archive-smoke/` fixture root를 쓴다. fixture는 synthetic Codex record 하나로 cold-start
titlebar dock launcher→view-switcher→card 실제 pointer, loading publish, worker gate release 뒤 ready action을 자동 검증한다.
ready 뒤 `resume`·`로그 보기`는 각각 pointer와 `⌘↵`·`⌘L`을 **서로 다른 cold AppKit process**로 보내 결과가 섞이지 않게 한다.
Codex action fixture와 별도로, Claude fixture는 직속 `~/.claude/projects/<project>/<session>.jsonl` 하나만
격리 HOME에 두고 assistant `message.model`을 포함한다. 이 scenario는 scanner가 nested `subagents`가 아닌 직속
Claude transcript를 고르고, parser의 model metadata가 세 줄 카드의 model line으로 투영되며, 명시적 재개가
`claude --resume <session-id> --permission-mode <기록된 모드> --model <기록된 모델>`의 provider-native argv로
향하는 것을 함께 고정한다. Codex 쪽 argv(`codex resume <id> --ask-for-approval <v> --sandbox <v> --model <m>`)는
`resume-pointer`·`resume-keyboard`가 같은 방식으로 고정한다 — 두 fake provider 모두 **정확한 인자 수**를
요구하므로 어느 한 축이 빠지면 초록이 될 수 없다. summary에는 모델명·세션 id·경로·원문을
남기지 않고 fake-exec verdict만 남긴다. stale replace와 multi-state capture는 동일 command의 별도 scenario다.

이 fixture는 일반 controlled-smoke의 80×24 zero-backing 시작을 재사용하지 않는다. 첫 paint 전에 실제
Metal view의 backing metric을 session에 전달해, probe가 존재하지 않는 가상 좌표가 아니라 사용자도 누를 수 있는
titlebar launcher와 dock slot만 관측하도록 한다.

그 backing metric이 **기계마다 다르면 안 된다**. AppKit은 기본으로 창을 화면 안으로 줄이므로 fixture가 여는
1920×1200 pt는 작은 화면에서 조용히 잘리고, 그러면 같은 코드가 화면 크기에 따라 다른 답을 낸다 — 실측(2026-09-15)으로
로컬은 터미널 135열로 열려 통과했는데 GitHub macOS 러너는 38열로 잘려 확장 detail이 설 자리가 없었고
`timeout_observeLoading`으로 죽었다. 그래서 fixture 창만 `constrainFrameRect`를 무시한다(`MaruUnconstrainedFixtureWindow`).
제품 창은 이 클래스를 쓰지 않으므로 "타이틀바를 화면에 남긴다" 규칙은 그대로다. 그리고 요청값이 아니라 **실제로 열린**
content 크기를 `agent_session_archive_smoke_content_size`로 summary에 남긴다 — 이 값이 기계마다 같아야 판정이
기계 독립이라고 말할 수 있고, 다르면 `surface_cols` 같은 계수기를 역추적하지 않고 바로 안다.

**합성 입력의 좌표도 같은 성격이다.** 포인터는 `NSEvent.mouseEvent(... windowNumber:)`로 창 좌표를 그대로
쓰지만, 휠은 AppKit에 생성 API가 없어 `CGEvent`를 거친다 — 그 `location`은 **주 디스플레이 기준 전역 좌표**라
창 좌표를 그대로 넣으면 `NSEvent(cgEvent:)`가 `주화면높이 - y`로 뒤집는다. 실측(2026-09-15): 카드 중심이
창 좌표 y=831인데 주 화면 1080인 로컬에서는 249로 와 뷰 픽셀 951에 떨어졌고, 582픽셀 어긋났는데도 그 자리가
우연히 도크 안이라 통과했다. 주 화면이 낮은 러너에서는 창 밖으로 나가 도크가 휠을 아예 못 받았다
(`scroll_dispatched=true`인데 목록은 그대로). 그래서 되돌아올 값이 창 좌표가 되도록 넣고, **그 왕복이
성립했는지를 fixture가 스스로 단언한다** — 어긋나도 「보냈다」로는 기록되므로 단언이 없으면 다음 사람도
같은 것을 성공으로 읽는다. 떨어진 자리는 `agent_session_archive_smoke_scroll_point`로 남긴다.

- fixture는 실제 archive scanner와 detail worker를 통해 목록→inline expanded card를 연다. `AppSession` private method를
  직접 호출하거나 provider transcript를 terminal에 write하는 우회는 금지한다. Swift는 `MaruMetalTerminalView`가
  평소 쓰는 mouse/key ABI 경로로만 down/up 및 `⌘↵`/`⌘L`을 보낸다.
- 입력 좌표는 상수/창 크기 추측이 아니라 **직전에 paint·publish된** cold-start titlebar dock launcher, dock view-switcher, session-dock card tree와 detail action tree의
  smoke 전용 읽기 probe에서 얻는다. probe는 request generation, stable identity, enabled bit, backing-pixel rect와
  관측 counter만 읽으며 intent를 실행하거나 worker/state를 변경하지 않는다. 따라서 probe 자체가 테스트의 두 번째
  action path가 되지 않고, stale frame/rect이면 fixture는 실패한다.
- loading capture는 sleep race로 만들지 않는다. detail worker는 fixture에서만 닫힌 test gate를 만나고, card action 뒤
  loading frame·spinner/skeleton·disabled action tree가 present된 것을 먼저 capture한다. gate release 뒤 동일 identity의
  ready frame을 기다린다. 이 gate와 fixture input은 일반 앱, 일반 refresh, 실제 provider log에서 완전히 비활성이다.
- resume과 reveal은 각각 pointer·keyboard의 clean process scenario를 하나씩 가져야 한다. resume 두 scenario는
  fake `codex`/`claude` executable이 남긴 provider-kind·argument count·argument position verdict가 같고
  `codex resume <synthetic-id> --ask-for-approval <v> --sandbox <v>` 또는
  `claude --resume <synthetic-id> --permission-mode <v>` 외의 shell wrapper·prompt text·추가 인자가 없음을
  확인한다. **모드 플래그는 선택적으로 받지 않는다** — fixture transcript가 그 모드를 적고 있으므로, 플래그가
  빠진 argv도 통과시키면 "기록된 권한 모드를 그대로 되살린다"([agent-session-list.md §5](../agent-session-list.md))가
  깨져도 verdict가 초록이 된다. reveal 두 scenario도 allow/reject count와 source-identity verdict가 같아야 한다. 실제 provider
  binary, 계정, 네트워크, 사용자 이력은 실행하지 않는다.
- **exact-live는 현재 미구현/차단 상태다.** 2026-08-03 macOS POC에서 일반 PTY child의
  `KERN_PROCARGS2` 조회가 argv-only payload(29 bytes)를 돌려 provider가 tool child에 둔
  `CODEX_THREAD_ID`/`CLAUDE_CODE_SESSION_ID`를 읽지 못했다. 따라서 path·mtime·활동시각 추측이나 test-only mapping
  주입으로 `focus_live`를 보이게 해서는 안 된다. Codex는 provider 공식 hook payload를 `MARU_PANE_ID`에 묶은
  명시 mapping으로, Claude는 현재 statusline mapping과 공통 lifecycle/사용자 설정 보존 정책으로 재설계·승인한 뒤에만
  다시 연다. 그 전에는 action을 materialize하거나 success fixture를 추가하지 않는다.
- stale scenario는 detail gate가 열린 뒤 worker가 source를 다시 검사하기 **전** fixture가 source를 atomic replace해
  만든다. 그러면 worker의 no-follow `(device,inode)` 재검증 실패가 stale DTO와 disabled action tree를 publish해야 한다.
  별도 reveal-recheck scenario는 ready 뒤 source를 replace하고 `로그 보기`를 실행해 external-open count 0만 요구한다.
  이는 ready frame을 즉시 stale이라고 오인하지 않으며, replacement 뒤 refresh/detail publish가 action table과 pointer
  capture를 폐기하는지는 stale scenario에서 별도로 검증한다.
- `detail-close-reopen` scenario는 ready inline card의 **같은 published card rect**를 다시 pointer click해 disclosure를
  닫고, 새 request gate를 arm한 뒤 같은 rect를 다시 click해 재연다. 첫 request와 재열기 request id는 달라야 하며,
  닫힌 동안 resume/reveal capability는 present되지 않아야 한다. 재열기 loading→ready와 전 과정의 active terminal
  surface id·전체 Term 수 불변을 한 cold AppKit process에서 확인한다. 이 scenario는 provider action을 실행하지 않으며,
  `same card toggle`이 별도 tab/surface를 만들지 않고 detail capability와 worker request만 정확히 폐기·재발급하는지
  증명한다.
- **snapshot-replace stale-up scenario**는 detail이 ready인 기존 completed tree에서만 시작한다. fixture는 일반
  refresh slot을 실제 pointer click해 archive scan을 요청하고, fixture 전용 scan gate가 worker discovery 전에 도달한
  것을 기다린다. 그동안 old snapshot·ready action은 그대로 paint된다. fixture는 그 published resume rect에
  `mouseDown`만 보낸 뒤 source를 같은 디렉터리에서 atomic replace하고 gate를 푼다. 새 immutable snapshot이
  publish되면 exact `{provider, session_id, device, inode}`가 달라진 disclosure는 stale이 되고, replacement card에는
  old detail capability를 materialize하지 않으며 old pointer capture와 action table을 먼저 폐기해야 한다. 그 다음
  **old backing rect에** 일반 `mouseUp`을 보내도
  fake provider argv·새 Term·external-open이 하나도 생기지 않고 active terminal surface id·전체 Term 수가
  baseline과 같아야 한다. source/ID/path/원문이나 callable action identity는 fixture ABI를 통과하지 않는다.
  scan gate와 refresh probe는 이 named isolated smoke scenario에서만 host가 명시적으로 사용하며 일반 refresh,
  provider history, 제품 설정에는 도달하지 않는다.
- **expanded-scroll-anchor scenario**는 ready inline detail을 연 뒤 실제 `MaruMetalTerminalView.scrollWheel`의
  precise backing-pixel gesture로 그 **동일 expanded card**가 content clip top을 부분적으로 가로지를 때까지 내린다.
  fixture는 일반 refresh pointer와 scan gate로 scan을 멈추고, 같은 inode를 보존한 별도 fixture record의 mtime만 바꿔
  replacement projection의 순서를 바꾼다. publish 뒤에는 원시 provider/session/path 대신 기존 detail request id와
  read-only raw card-rect probe만 비교한다: request id가 유지되고, anchor card의 raw top(따라서 intra-card pixel)이
  refresh 전과 정확히 같아야 한다. clip된 visible rect나 화면 행 번호를 비교하면 top edge가 항상 같은 값으로
  포화되어 anchor 결함을 숨길 수 있으므로 금지한다. worker 완료 전에는 retained snapshot의 raw rect가 유지돼야 하고,
  완료 뒤 새 published tree generation이 아니거나 새 card가 materialize되지 않았거나 raw top이 달라지면 실패한다. 이 gesture와 refresh는 모두 일반 AppKit
  event route를 타며, probe는 읽기 전용이고 scan/detail/action/scroll state를 변경하지 않는다. summary에는 opaque
  request id나 source metadata를 쓰지 않고 `scroll_dispatched`, `anchor_before/after_present`,
  `anchor_raw_top_preserved`, `anchor_snapshot_reordered` 같은 boolean verdict만 남긴다.
- reveal 성공 scenario도 host의 외부 앱 열기를 호출하지 않는다. Swift가 smoke 모드에서 same
  `take_file_tree_external_open` consumer를 drain해 allowlisted fixture token과 횟수만 summary에 기록한다.
- artifact는 ready session **목록**, loading/ready/stale inline expansion의 **1920×960 backing-pixel fixture 창** 제품 Metal PPM·PNG와 redacted key/value summary다. 목록 capture는 published card/action tree만 확인한 첫 frame이 아니라 detached rich-text artifact가 poll·atlas 연결된 뒤의 다음 ordinary frame에서만 요청한다. 한 프레임 뒤 종료하는
  일반 `MARU_SCREENSHOT` 훅은 쓰지 않고, smoke process 안에서만 여러 completed Metal frame을 readback하는 capture
  sink를 쓴다. sink는 이미 paint·publish된 probe가 증명한 상태에서만 **다음 동일 frame**의 renderer output 복사를 요청한다.
  `resume-pointer` scenario는 card click 전의 ready 목록(서로 다른 synthetic record 세 개)·loading·ready, `detail-stale` scenario는 loading·stale를 각각 한 장씩 남긴다. `expanded-scroll-anchor`는 refresh 전·후의
  scrolled expanded-card frame을 각각 남긴다. 두 장은 layout goldens가 아니라 raw-top boolean verdict의 사람 검토
  보조이며, 동일 card가 clip top을 가로지른 상태와 refresh 뒤 보존된 상태를 보여준다.
  request는 fixture root 아래의 고정 상대 artifact 이름만 받을 수 있고, 일반 실행·Chrome Lab·provider 입력에는
  도달하지 않는다. capture 요청·copy 완료는 frame/action/worker state를 바꾸지 않으며, pending request는 한 장을 쓴 뒤 즉시
  사라진다. summary에는 frame request id,
  input source(pointer/keyboard), enabled/disabled action count, fake argv verdict, reveal success/rejected/stale-identity count,
  actual worker scan/detail completion 및 screenshot path만 남긴다. session id·title·prompt·absolute path·raw JSONL은
  artifact·stderr·PR image에 남기지 않는다.

이 fixture는 provider-native binary가 실제 계정 세션을 재개한다는 보장은 아니다. 그 수동 검증은 사용자가 명시적으로
승인한 실제 이력에서만 하며, CI evidence와 섞지 않는다.

#### 실제 한자 후보창 문맥 확장 (2026-10-19 구현·실제 검증 완료)

확장 전 실측: 권한을 모두 통과한 실제 HID 실행에서 `ㅎ → 하 → 한` marked text와 검색 owner는 정상으로
관측됐다. 처음 한 실행의 `ㅎ` 즉시 commit은 다음 실행에서 재현되지 않았으므로 원인이
확정된 제품 결함으로 분류하지 않는다. 초기 테스트 config의 Option-as-Meta 우회는 기존
CR6d와 같은 `input.option-as-meta=false`로 제거한다. 이 설정으로도 Option-Return이
`setMarkedText(한)` → `insertText(한)` → `insertNewlineIgnoringFieldEditor`를 발생시키고
후보창은 열리지 않았다. 같은 transaction의 `selectedRange`는 계속 `{0,0}`이다.
확장 전 검색창은 editor 문서 context가 아니므로 host의 terminal fallback을 사용했다.
즉, 검색어의 실제 선택 위치·주변 문자열·replacement range를 입력기에 제공하지 않았다.
이것은 anchor 위치 수정이나 test-only 임시 문자열로 대신할 수 없는 별도 입력 계약이다.

사용자가 확장안을 승인했다. 구현 내용과 검증 범위는 아래와 같다.

설계 검토에서 late callback의 generation 숫자만 현재 view에 보관하면 재진입 뒤 과거 callback을
구분하지 못하는 구멍을 확인했다. 검색 세대마다 별도 `NSTextInputClient`/context를 만들고 고정한
owner token으로 forward한다. 이전 client는 새 검색 owner나 terminal에 callback을 전달하지 않는다.
텍스트 projection은 최대 256-byte query와 256-byte marked text의 bounded 중립 모델로 두고,
실제 query는 key transaction 끝에서만 failure-atomic하게 갱신한다. OOM/잘못된 범위 거부 뒤
물리 키를 재생하지 않으며, blur 확정이 실패하면 owner 전환도 거부한다.

1. `OverlayInput`의 canonical query/preedit를 권위로 유지하고, UTF-16 선택·marked 범위·
   substring 및 replacement의 순수 계산을 L3 중립 모델에 둔다. Swift에 검색어 사본이나
   test-only 후보 문맥을 제품 권위로 추가하지 않는다.
2. AppSession의 명시적 search owner와 입력 세대를 고정한 읽기/쓰기 adapter로 AppKit을
   연결한다. `imeEnd` 전 확정 대기 문자열도 같은 transaction의 문맥 질의에 일관되게
   투영한다. chrome 전용 state/substring export를 추가하고 ABI를 232로 올렸다(main의 Inspector ABI 231 이후). 기존 editor export는 유지한다.
3. `selectedRange`, `markedRange`, `attributedSubstring`, `insertText`의 replacement를
   같은 문서 축으로 해석한다. 범위 밖·surrogate 중간·UTF-8 한계·OOM은 query를 훼손하거나
   다른 owner/terminal로 재지정하지 않는다. marked만 바뀌는 동안 필터를 확정하지 않는다.
4. 검색창의 후보 요청·탐색·취소/선택 키 소유권을 명시하고, terminal의 기본 Meta 키 및
   Enter 정책과 섞지 않는다. Escape의 후보 취소와 검색 전체 지우기, blur의 원 검색어
   확정, 늦은 callback의 세대 폐기를 각각 검증한다.
5. terminal의 PTY·확정 callback·화면 세대 불변 reducer는 유지한다. 검색 전용 관측 schema는
   query/preedit·고정 owner·원본 callback 카운터를 함께 검사하여 실제 후보 preview와 취소를 구분한다.
6. native 범위/실패-원자성, stale client의 쓰기·읽기 거부, 실제 HID·새 후보창
   ownership/lifecycle·PNG/OCR·anchor, 취소·한자 선택·terminal 복귀를 각각 검증했다.

실측(2026-10-19): 권한을 통과한 b8fda785 관측 앱으로 새 app-owned 후보창을 5회 열고
Escape로 닫았다. WindowServer 소유권·PNG/OCR 증거는 확보했지만 전체 live 성공은 아니다.
실제 OS는 요청 중 원문 `한`을 insert한 뒤 선택 후보 `韓`을 marked preview로 보내고,
취소 시 원문 `한`을 다시 insert했다. 기존 판정자가 이 중간 상태를 모델링하지 않아 거부했다.
또한 기존 projection은 pending commit 뒤 marked replacement가 오면 확정 원문까지 제외하여
검색어/필터를 비울 수 있었다. key transaction의 마지막 확정 문자열(상한 256 byte)을 별도로
준비해, marked preview가 이를 지우지 않도록 수정했다. 새 판정자는 요청 후 확정 query `한`과
preview `韓`, 취소 후 query `한`·빈 preedit 및 구간당 정확히 1 callback만 허용한다.
preview가 남거나 query가 비워짐·중복 callback·PTY/owner drift는 거부한다.

수정 빌드 `cf767d417aa9371f1dd0324e8f4ec7d573d4d9652fb1f4523652e29990807d4c`의
callback gate와 실제 live gate가 모두 통과했다. live는 실제 후보창 5회 취소와 별도 6번째
후보창에서 `韓` 선택, 조합 중 terminal click 뒤 원문 `한` 확정 및 terminal typing 복귀를
확인했다. 독립 query 전이와 PNG/OCR 판정도 통과했다. artifact는 저장소 밖
`maru-session-dock-ime-preview-final-grant-20261019/run/`의 `result.json`, `candidate.json`,
`candidate-query-verifier.json`, `candidate-pixel-verifier.log` 및 단계별 capture로 보존한다.
초기 timeout·권한 거부·이전 projection/판정자 실패 기록은 삭제하지 않고 성공과 분리한다.

근거: Apple `NSTextInputClient`의 selectedRange는 실제 text storage 안의 선택이고,
substring과 replacement도 같은 storage 범위다. 공개 계약:
[selectedRange](https://developer.apple.com/documentation/appkit/nstextinputclient/selectedrange()),
[attributedSubstring](https://developer.apple.com/documentation/appkit/nstextinputclient/attributedsubstring(forproposedrange:actualrange:)),
[insertText](https://developer.apple.com/documentation/appkit/nstextinputclient/inserttext(_:replacementrange:)).
