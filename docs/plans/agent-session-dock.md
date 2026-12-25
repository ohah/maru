# 에이전트 세션 기록 도크 구현 계획

> **2026-12-25**: macOS 는 이 도크 화면을 지우고 [「이전 대화」 창](../agent-session-list.md)으로 바꿨다. 남은 뜻은 Windows 도크와 중립 컴포넌트의 계약이고, macOS·AppKit 을 말하는 문장은 기록이다.

Codex·Claude 세션 기록 도크(AS1~AS4)의 구현 계획·완료 이력이다. 계약의 단일 출처는 [에이전트 세션 기록 도크](../agent-session-list.md)다.

## 에이전트 세션 기록 도크 (AS1·AS2·ML1~3b 구현, AS3-a/AS3-b 제품 SessionDock 연결, AS3 잔여 gate·AS4-a 구현)

우측 `agent_sessions`는 현재 열려 있는 Term의 보조 목록이 아니라, Codex·Claude가 로컬에 남긴 **검증된 사용자 세션 전체의 최근 목록**이다. 기본 scope는 전체이며, 살아 있는 세션은 선택적으로 이동할 수 있는 행일 뿐 후보 선정 조건이 아니다. 계약은 [에이전트 세션 기록 도크](../agent-session-list.md)가 소유한다.

> **AS4-c 보정(2026-08-03):** Codex·Claude resume/reveal AppKit fixture는 구현·검증됐지만 `exact-live`는 완료가 아니다. 일반 PTY child의 `KERN_PROCARGS2` 관측이 argv-only payload를 반환해 provider child 환경의 session ID를 읽지 못한 macOS POC 결과에 따라, path·mtime·활동시각 추측 또는 fixture-only mapping으로 action을 materialize하지 않는다. provider 공식 payload를 `MARU_PANE_ID`에 묶는 공통 mapping 설계가 승인되기 전까지 이 scenario는 차단 상태다.

1. **AS1** — provider-neutral record와 Claude/Codex parser, title/summary/filter/sort/dedup/redaction의 synthetic fixture TDD. 계약([agent-session-list.md](../agent-session-list.md) §4-3)이 요구하는 **streaming** parser는 AS5가 닫았다. 파일 전체를 한 버퍼에 올리던 구현(피크 실측 463 MB)과 그것을 방어하던 read cap들이 함께 사라졌다. 정렬 키의 마지막 갭(mtime 기준)은 AS6가 닫았다.
2. **AS2** — worker-only discovery/parse, no-follow identity recheck, cancel/generation, 앱 실행 중만 유지하는 file-identity parse cache, immutable snapshot publish. no-follow open 후 device·inode 재검사와 memory-only identity cache를 제공하며, refresh 중에는 이전 완료 목록을 보존하고 새 scan 종료 뒤 한 번만 swap한다. **AS2-a는 구현됐다:** backend-owned request generation·cooperative cancel·cancelled publish 폐기와 dock 재진입 latest-wins 재요청을 제공한다. main thread는 cache snapshot render·queue apply만 하며 I/O/parse/정렬/wait=0이다. persistent metadata cache는 개인정보 정책 승인 전 범위 밖이다.

   **AS2-b(동시 parse≤4)는 보류다.** 실측(2026-08-08) 결과 전체 스캔 비용의 97.5%가 JSON parse이고 I/O는 1.2초이므로, 병렬화 이전에 read cap 제거와 점진 publish(AS5)가 사용자 체감을 결정한다. 병렬 pool은 AS5 이후 남은 시간을 재고 판단한다.

   **bootstrap의 candidate/file/total cap은 AS5에서 제거됐다.** 이 cap들은 위 AS1 갭(전체 버퍼)을 방어하려고 존재하며, 그 부작용으로 **캐시 상태가 목록 길이를 바꾼다**(캐시 hit는 budget을 쓰지 않으므로 refresh를 반복할수록 보이는 세션이 늘어난다 — 실측 69→272개, 12회 반복에도 미완).
3. **AS5** — 계약이 이미 정한 것을 이행해 목록의 완전성과 결정성을 회복한다.
   - **AS5-a** streaming parser: 고정 버퍼 순차 읽기 + 줄 단위 소비. 파일 크기와 무관한 메모리.
   - **AS5-b** read cap 제거: candidate/file/total cap을 없애고 시간 상한 하나만 남긴다. cap이 사라지면 캐시가 결과를 바꾸지 않는다.
   - **AS5-c** 첫 진입 점진 publish: 이전 완료 snapshot이 없을 때만 부분 snapshot을 발행한다. 부분은 TTL을 갱신하지 않고 "이전 snapshot 있음" 판정에도 쓰지 않는다.
   - **AS5-d** `partial` 노출: scanner가 이미 세는 불완전 신호를 DTO로 올려 header에 보인다. 계약(§4)이 요구하는데 통로가 없어 미구현이던 항목이다.
   - **AS5-e** worker 판정 개정(§3.1): 구버전 Codex를 포함으로 뒤집고, 판정은 파일 안 마지막 `session_meta`를 따른다.
   - 선행: `Result` 발행 종류를 배타적 union으로 정리해야 AS5-c가 기존 완료 불변식을 깨지 않는다.

   **AS5는 구현됐다.** streaming parser·cap 제거·점진 publish·`partial` 노출·worker 판정 개정이 모두
   들어갔고, 실측으로 목록이 라운드마다 337개로 같아졌다(이전에는 69→272로 늘며 12라운드에도 미완).
   적대적 검증 세 라운드가 상한 분기 둘, `errdefer` 누수 둘, 부분 진행 큐 누적, 점진 발행 판정 오류를
   잡아 함께 고쳤다.
4. **AS6 — 정렬 키와 방향 토글:** 계약([agent-session-list.md](../agent-session-list.md) §2.3)이 정한
   정렬을 이행한다.
   - **AS6-a는 구현됐다.** 정렬 키가 transcript의 마지막 활동 시각이다. 두 provider 모두 각 줄
     최상위에 RFC 3339 UTC `timestamp`를 싣고(실측 200,025건이 모두 밀리초 3자리 `Z` 한 형태),
     `Parser`가 그 **최댓값**을 남긴다 — 줄 순서가 시간 순이라는 보장이 없기 때문이다. 얻지 못한
     파일은 mtime으로 폴백한다(실측 40개 중 1개). 카드의 `N분 전`도 같은 `lastActivityNs`를 읽어
     목록 순서와 표시가 갈리지 않는다. **근거:** mtime으로 정렬하면 로컬 이력 362개 중 257개(70%)가
     제자리가 아니고, Claude 쪽 최대 차이가 144시간이다(2026-08-08 실측).
   - **AS6-b는 구현됐다.** header의 `로컬` label과 refresh 사이 trailing slot에 최신순/오래된순
     토글이 있다. 방향은 표시 계층에서만 바꾸고(filtered index를 뒤집는다) 스캔 순서는 최신 우선을
     유지한다. 앱 실행 중에만 유지하고 디스크에 쓰지 않는다. 최소 도크 폭(120pt)에서는 header
     utility가 제목을 밀어내므로 좁은 폭에서는 토글을 발행하지 않는다.
   - **AppKit gate(2026-10-05):** `mise run macos-agent-session-archive-smoke`의 `sort-toggle-pointer`가
     published 토글 hit rect를 실제 `NSView` mouse 경로로 두 번 눌러, 정렬 모드(probe `state`)와 **첫 카드**(카드
     probe `state` = 스냅샷 배열 서수, 최신순이면 0)가 바뀌었다가 원래로 돌아오고, 그 사이 토글·refresh rect가
     움직이지 않으며(고정 slot) 활성 터미널·Term 수가 그대로인지 본다. 토글 rect는 `font-scale-rects` JSON
     (`sort_toggle`)에 들어가 14pt/24pt 동일·2× 두 배(±1px)를 함께 단언한다. 그 픽스처는 그룹이 하나라 **그룹이
     둘 이상일 때의 순서**(그룹 안은 뒤집히고, 가장 오래된 기록의 그룹이 맨 앞 — 그룹 순서는 목록에 처음 나타난
     순서라 섞여 있으면 꼭 거꾸로가 되지는 않는다)와 **맨 위로 스크롤·스캔 결과 순서 불변**은 headless 판정자 둘
     (「정렬 토글은 그룹 안 순서를 뒤집고 …」·「정렬 토글은 맨 위로 스크롤하고 …」)이 본다.
     **남은 것:** 정렬 결과의 실제 이력 대조는 개인 데이터라 CI에 넣을 수 없다(수동). 「디스크에 쓰지 않는다」는
     판정자가 아니라 구조로 보장된다(정렬 상태를 저장하는 코드가 없다). 빠른 더블클릭은 두 번째 down 을 도크가
     삼켜 한 번만 바뀐다(의도 — 위 fixture 는 두 번의 별개 클릭이다).
5. **ML1** — `src/chrome/ui/layout.zig`가 typed `UiLength`와 border-box `UiRect`, measure callback, row/column flex, grow/shrink freeze 재분배, min/max, margin/padding/gap, justify/align-self, overflow clip result를 allocation 없이 계산한다. invalid/indefinite input은 error와 empty rect로 fail-close하며, pure test가 px/percent/auto/fill, tiny content, NaN/범위 오류, clip을 고정한다. 이는 한 parent의 sibling solver일 뿐 `UiTree`·draw/hit-test·제품 UI는 아직 만들지 않는다.
6. **ML2a** — `src/chrome/ui/tree.zig`가 `container`/`card`/`text` value builder, global duplicate-id fail-close, bounded frame-buffer tree build, parent/clip ancestry와 nested rect offset overflow fail-close, successful-only rebuild counter를 pure test로 고정했다. 이 tree는 TUI cell/ANSI path를 읽지 않지만, draw/hit-test/focus/scroll 또는 제품 Session Dock은 아직 소비하지 않는다.
7. **AS3** — scope와 snapshot-only search, 접이식 workspace group, 세 줄 카드의 데이터 투영과 AS3-a/AS3-b의 Metal component·published-tree pointer lifecycle은 구현됐다. AS3-c1은 `ui/scroll_area.zig`의 integer backing-pixel projection으로 partial visible range와 같은 content clip을 만들며, host가 terminal/sidebar/notification과 분리된 dock wheel residue로 이를 소비한다. AS3-c2는 snapshot 교체와 resize에서 first partially-visible card의 exact `{provider, session_id, device, inode}` anchor와 intra-card backing-pixel offset을 복원하고, identity가 없거나 group이 접혀 materialize되지 않으면 numeric offset만 새 상한에 clamp한다. PageUp/PageDown/Home/End는 search 비포커스에서 같은 state를 움직이고 residue를 비운다. `partial-scroll` Lab은 component→CoreText atlas→제품 Metal PPM/PNG/JSON readback을 고정하고, `expanded-scroll-anchor` isolated AppKit fixture는 실제 `NSView.scrollWheel`·refresh·새 published generation·전후 Metal capture를 확인한다. Lab은 fixture input이므로 actual `AppSession` worker/snapshot E2E를 뜻하지 않으며, 시각 결과가 바뀌는 PR은 이 capture를 gh 내장 `--attach`로 PR 본문에 포함한다.
8. **AS4** — 행 click/Enter가 provider 실행 없이 dock-local archive detail을 열고, detached worker가 no-follow open·device/inode 재검증 뒤 마지막 512 KiB의 recent turn/action summary를 공통 redaction과 함께 publish한다. `SessionDock`의 `ExpandedSessionCard`가 한 stable identity만 dock scroll area 안에서 `closed/loading/ready/stale/unavailable` disclosure로 연다. 기본/expanded row와 action rect·clip·scroll projection은 같은 completed tree를 쓰며, pointer/`⌘↵`/`⌘L`은 그 published ready action capability만 resolve한다. 같은 card toggle, scope/search/group close, stale source reveal 차단, inline ready/loading/stale readback, Codex·Claude pointer/key resume/reveal fixture는 연결됐다. **AS4-d legacy archive-tab 제거도 구현됐다:** row activation은 `agent_session_inline_detail` 하나만 갱신하며, archive 전용 `TermRuntime` state·Term/tab 생성·sentinel surface·pane renderer·body pointer/key routing은 없다. detail backend 결과는 `surface_id == 0` 같은 숨은 소유자 표식 없이 dock-local request identity 하나로만 수신한다. close·scope/search/group 전환·snapshot identity 교체는 published dock action tree를 먼저 폐기한 뒤 DTO를 해제하거나 stale로 전이한다. 전용 AppKit fixture가 card activation 전후 active terminal surface id와 전체 Term 수가 같음을 loading/ready/stale에서 확인한다. **같은 card close/reopen AppKit fixture도 구현됐다:** ready card를 같은 published pointer rect로 닫은 뒤 resume/reveal capability가 사라진 것을 확인하고, 새 gate 뒤 재열기 loading→ready의 request id가 이전 id와 다르며 전 과정의 active terminal surface·Term 수가 불변임을 검증한다. **snapshot-replace stale-up AppKit gate도 구현됐다:** physical refresh → worker scan gate → old ready resume `mouseDown` → atomic source replace → immutable snapshot publish/stale capability → old rect `mouseUp` 순으로, old action capture가 새 provider argv·Term·external open을 만들지 못함을 실제 host input path에서 확인한다. **AS4-e는 구현됐다:** 640pt 자동 도크에서 4행 header·3행 control/group·6행 divider list와 `1.5ch` outer padding, bold title/group, 10행 inset detail, 3행 action 및 `0.5ch` sibling gap을 같은 completed tree로 계산한다. B1-button-b는 action의 measured label/SVG group final-pixel placement를 완료했다. **AS4-f-a는 구현됐다:** logical spacing의 16pt/12pt action inset, 18pt icon, 8pt gap과 48pt minimum action height를 backing scale에서 resolve한다. **AS4-f-b는 구현됐다:** `DockMetrics`가 root/header/scope/search/group/card/detail/action/scroll metric을 단일 snapshot으로 resolve하며 build·view·virtualization·wheel이 이를 함께 읽는다. terminal cell metric은 text의 보수적 수평 truncate fallback만 맡고 dock rect/hit target을 움직이지 않는다. extreme scale은 포화 산술로 fail-close한다. 기본/큰 terminal font와 1×/2×의 actual AppKit rect JSON 비교는 이 구현의 다음 시각 검증 gate로 남긴다. snapshot replacement stale race와 expanded-card scroll anchor의 active AppKit E2E는 완료됐고, exact-live와 기본/큰 terminal font의 1×/2× actual AppKit rect JSON 비교는 별도 잔여 gate다. 실제 사용자 이력 resume은 CI가 아니라 사용자가 승인하는 수동 gate다.

   **AS4 snapshot-replace stale-up 정정(현재):** 위 단락의 “다음 slice” 및 “남은 … stale race” 표기는 과거 계획이다. 현재 fixture는 ordinary `refresh` pointer → detached scan gate → old ready `resume` `mouseDown` → same-directory atomic source replace → immutable snapshot publish → stale/old-capability unmaterialized → old backing rect `mouseUp`을 한 cold AppKit process에서 검증한다. old capture는 provider argv·external open·Term 생성/전환을 전혀 만들지 않으며, scan gate는 worker discovery 전에만 대기하므로 main actor의 retained-list paint를 막지 않는다. expanded-card scroll anchor와 terminal font 14pt/24pt × render scale 1×/2× dock/action rect JSON은 실제 AppKit E2E로 완료됐다. 후자는 published tree의 header/scope/search/first·expanded card/resume/reveal border rect가 font마다 동일하고 2× backing rect가 정확히 두 배인지 확인한다.
9. **B1-text** — 제품 rich Chrome text는 `NativeMetalCell{row,col}`만 쓰지 않고 `GpuGlyph`의 final pixel rect를 별도 전달한다. `chrome_draw_lowering.RichTextArtifact`는 semantic text origin·clip-aware cell span·foreground를 보관하고, 완성된 CoreText/atlas `GlyphQuadFrame`을 shared atlas UV의 GPU glyph pass로 내린다. AppSession은 SessionDock text/style/rect/icon/grid key가 같으면 renderer-neutral shaped record와 placement를 재사용해 CoreText를 다시 호출하지 않으며, `ChromeTypography` token·platform primary/fallback generation·scale 파이프라인만 이 cache를 폐기한다. terminal `font.*` 변경은 Chrome cache 입력이 아니다. ABI v158의 atlas-pixel origin은 multi-pane atlas 성장 뒤에도 UV를 다시 정규화한다. `macos-chrome-lab-smoke`도 반드시 같은 artifact의 `appendGpuGlyphs` 결과만 product Metal readback에 넘긴다. Lab이 `row × cellHeight`로 GPU glyph 위치를 다시 만들거나 fixture용 nudge를 더하면 semantic origin의 sub-cell offset이 사라져 실제 화면과 다른 capture가 되므로 금지한다. readback은 `rich_text_rasterized=true`를 요구한다. **B1-doc은 `ChromeTextRole`의 UI primary-face 분리, 9개 type token, measured line-box alignment, system UI/Jetendard font-review와 AppKit capture gate까지 고정했다. B1-button 구조는 `UiNode.button`·primary/secondary/disabled visual·same-tree pointer/key action까지 구현됐다. B1-button-a는 archive action의 SVG icon과 한글 label을 별도 draw op로 내고 label만 measured artifact/CJK ellipsis로 이관했다. B1-button-b는 worker-owned `center-in-content`/`leading-icon-group` policy로 CJK ellipsis advance, line box, SVG icon optical box와 group centre를 하나의 immutable record+placement artifact에 넣고, cache hit는 `shapeFromRecords`만으로 shared atlas를 재사용한다.** 이 단계는 headline typography 전체 이관을 대신하지 않는다.
