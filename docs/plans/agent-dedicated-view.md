# 에이전트 전용 화면과 비대화형 닫기

## 사용자 결정 (2026-12-06)

에이전트 화면을 일반 워크스페이스에서 분리한다. 보이기/숨기기는 표시만 바꾸고 실행 종료와
분리한다. 메인은 대화 AI 선택·대화 화면·작업 현황만 제공한다. 실행용 AI·worker·내부 허브
정보 및 실행 터미널은 고급 설정/실행 기록으로 모은다. 기존 provider/model 선택과 세션/큐/이력을 보존한다.
추가 요청: CLI/MCP pane 닫기가 종료 확인창에 걸려 멈추는 경우를 재현하고 처리한다.

## 구현 계약

- 2026-12-20 작업 Pane 통합. 분할, 일반 탭 추가, 다른 Pane 병합 시 표시 단위를
  [허브 계약](../agent-control-hub.md)에 맞춰 바꾼다. 전용 화면은 관리 터미널 하나일 때만
  유지한다. 일반 워크스페이스에 들어간 실행 기록은 해당 Term을 따라 이동·복원한다.
- 기존 Terminal/Tab 실행·렌더·입력·persistent host를 재사용하되 agent view를 명시적으로 분류한다.
  일반 workspace 목록·검색·탭 순환·드래그 대상에 섞지 않는다. 일반 사용자 탭에서 실행해도
  그 탭을 agent로 바꾸지 않는다. 표시를 숨겨도 provider PID/PTY/작업은 유지한다.
- 전용 화면을 숨기면 이전 일반 workspace로 돌아간다. 이전 대상이 사라졌으면 살아 있는 일반
  workspace로 돌아간다. 일반 workspace가 없으면 기본 workspace를 준비한 뒤 전환하며 실패 시
  현재 화면과 실행을 유지한다. UI의 닫기/단축키와 명시적 실행 종료는 별개다.
- workspace v1 additive metadata로 전용 화면 분류와 돌아갈 workspace를 보존한다. 저장된
  분류는 표시용이며 agent 권한이 아니다. 신원·lease·자원 잠금은 기존 broker의 kernel/runtime proof만 사용한다.
  이전 저장본의 관리 Term도 확인된 broker 연결로 분류하고 미확인/일반 Term은 임의로 숨기지 않는다.
- Claude/Codex는 대화 AI 선택, 모델은 해당 provider 모델이다. 실행용 provider/model은 고급
  설정에서 기존 독립 값을 유지한다. 작업 수는 실행/대기/완료·실패/취소를 구분한다.
- 명시적 CLI/MCP terminal/pane/workspace 닫기는 running-job 확인창을 생성하지 않고
  실제 지정한 범위만 닫는다. 기존 사용자 GUI 닫기 보호는 유지한다. 미저장 문서·미확정 snapshot·
  브라우저 확인 등 별도 보호가 필요한 경우 UI modal에 묶지 않고 명확한 비성공 결과를 돌려준다.
  unrelated overlay/다른 대상의 확인은 자동 수락하지 않는다. deferred action은 실행 직전 대상·권한을 다시 검사한다.
  자기 호출 프로세스가 든 pane을 닫으면 호출자도 종료되므로 외부 observer로 실제 제거/종료를 검사한다.

## 2026-12-20 작업 Pane 회귀 검사

MCP가 실행 터미널 자체를 분할했을 때 자식이 같은 워크스페이스에 남고, 별도 터미널에서
그 카드에 접근할 수 있어야 한다. 수정 전에는 명시적 분할, 탭 추가, 백그라운드 브라우저,
다른 Pane 병합의 네 경우에 전용 표시가 남았다. `test-agent-hub-native`는 각 경우의
카드 수와 현재 터미널을 확인한다. 분할 뒤 다른 탭을 모두 닫아도 이름과 고정이 유지돼야 한다.
입력기 조합 중 전환 거절은 구조 변경 없이 끝나야 하며, 재연결 시 표시용 정보로 권한을 얻을 수 없다.

`test-agent-view-app.py`가 실제 AppKit·PTY에서 테스트용 공급자와 CLI 관측자를 구동한다.
`agents.png`와 `split.png`에서 탭 막대와 카드를 대조하고, `split-layout.json`과 `result.json`에서
부모·자식 ID, 번호 단축키, 실행 기록, 중지 후 복귀와 정상 종료 후 복원을 확인할 수 있다.
`test-agent-hub-lifecycle-app.py`의 중지 검사는 첫 클릭 전 창 상태도 저장한다. 비활성 창에서는
AppKit이 자동화 클릭을 소비해 설정 화면이 열리지 않는 현상을 재현했다. 해당 이벤트만 첫 클릭으로
허용한 뒤 실행 중과 유휴 상태 모두 중지 요청 취소 및 재확인이 통과했다. 이때 창 활성화를 억제한
진단용 Swift 호스트를 사용했다. 아래의 과거 실제 모델·배포 검증과는 범위가 다르다.

## 단계와 검증

- [x] 표시/실행 분리 모델·저장 codec·이전 저장본 호환
- [x] 일반 workspace 투영/탭 순환/입력·닫기 경계 및 전용 화면
- [x] 간소화한 메인 UI·고급 설정/기록·상태별 작업 수
- [x] CLI/MCP 비대화형 종료와 native host 종료 증거
- [x] actual AppKit/PTY 전후 PNG·복원·창 이동·실제 AI·20개 구분된 공격 조건·통합 5회

UI 변경은 제품 Metal 캡처와 published UiNode 입력으로 검사한다. provider fixture와 실제 AI,
OS 종료 증거와 GUI 제거는 구분한다. 전체 AppHostABI는 CI에서 실행하며 로컬은 좁은 gate를 사용한다.
최종 CI·PR·머지는 각각 결과를 확인한 뒤 기록한다.

## 후보 검증 기록

증거 루트는 `/Users/yoonhb/Documents/maru-validation/agent-dedicated-view-20261206`이다.
`dedicated-build-08.log`: UI/model 47, 표시/codec 32(행동 4 + 익명 import 28), native 39,
viewport 39, automation-native 14 통과. CLI/MCP contract는 build-04의 49/64 통과다.
실제 통합 회차는 `final-round-N/receipt.json`의 앱 SHA와 각 도구의 binary manifest를 함께 대조한다.
동일 제품 빌드에서 표시/복원 29조건, 비대화형 종료 7조건, 기존 GUI 종료·이동, 병렬·독립 허브,
provider/model/task UI를 순서대로 실행한다. 완료 회수와 실제 AI는 최종 확인 뒤 아래에 남긴다.

첫 `ui-main-01`은 실행 파일 대신 .app 디렉터리를 인자로 준 하네스 오류로 제외한다.
`view-lifecycle-01`은 published control의 surface 식별자 누락을 확인한 후보 실패이며 수정 뒤 재검증했다.
`view-lifecycle-02`는 SIGTERM 직후의 비동기 저장본을 정상 Quit으로 간주한 잘못된 cohort다.
정상 Quit/확인 입력으로 검사한 `view-lifecycle-03`과 최종 통합 회차를 복원 증거로 사용한다.
원래 실패 로그는 보존한다. 임의 SIGTERM 직전 선택의 동기 저장을 새로 보장하지 않는다.

### 구분된 적대적 조건

| # | 공격 조건 | 판정 경로 |
|---|---|---|
| 1–6 | role 누락, hub 누락, 잘못된 UUID, 미지원 role, role 중복, hub 중복 | workspace codec 손상 거절 |
| 7–10 | return 범위 초과, agent를 return으로 지정, return 중복, 음수 | workspace codec 손상 거절 |
| 11 | 모든 serialize/parse 할당 실패 | allocator failure/OOM 소유권 검사 |
| 12 | 저장 표시 label로 역할 획득/타인 종료 시도 | native 권한/종료 대상 불변 |
| 13 | 이전 ordinary workspace가 이미 닫힘 | native fallback |
| 14 | agent만 남은 창에서 숨기기 | native 새 ordinary 준비 |
| 15 | 검색/번호/탭 순환에 숨은 agent 삽입 | native ordinary 투영 |
| 16 | agent와 ordinary를 교차 삽입 | native tabs/surface_ptrs 정렬·선택 불변 |
| 17 | 반복 숨기기/열기와 Cmd+W | 실제 surface/PID/incarnation·큐 불변 |
| 18 | worker가 대화 도중 시작 | 실제 기존 focus 보존 |
| 19 | 미저장 editor를 MCP로 닫기 | 실제 UnsavedChanges·내용 surface·무모달 |
| 20 | 다른 대상의 수동 종료 확인 중 MCP 종료 | 실제 OverlayBusy·자동 수락 없음 |
| 21 | 닫힌 surface ID 재사용 요청 | 실제 비성공·observer 보존 |
| 22 | sibling 두 작업이 있는 pane 종료 | 실제 두 PID 종료·다른 pane 보존 |
| 23 | GUI 종료 확인 취소 후 재시도 | 실제 lease/큐 유지 후 native 종료 |
| 24 | idle worker 종료·형제 Term 보존 | lifecycle stop-idle/stop-sibling |
| 25 | 같은 pane의 다른 Term을 동시 대상 지정 | 실제 parallel fixture의 pane lock |
| 26 | 정상 Quit 후 hidden view 복원 | 실제 동일 provider/PID·중복 없음 |
| 27 | 독립 hub가 있는 다른 창으로 이동 | 실제 소유권·설정·작업 ID 보존 |
| 28 | 실행 중 provider/model 바꾸기 | 실제 UI/CLI 거절·기존 선택 유지 |

분류별 판정이며 순수 codec/OOM을 실제 OS 입력으로 세지 않는다.

작업 상세의 넘침은 UiNode의 clip 자체 누락이 아니라 `Frame.view`가 이미 스크롤을 반영한
고정 좌표의 text op를 native measured-text에 넘길 때 `above_scroll`을 지정하지 않아
`prepareRequest`에서 per-op clip이 사라진 것이 원인이다. `round-3/ui/agents.png`에 보존했다.
같은 measured-text 계약을 쓰는 session dock처럼 고정 좌표/개별 clip을 명시하고,
`task text keeps its viewport through measured text admission`에서 실제 producer→request 경계를 검사한다.
이전 `round-1..5`는 이 시각 결함 발견 전 후보이며 최종 통합 판정은 새 `final-round-1..5`로 구별한다.
자기 pane을 닫는 호출은 `close-self-1..5`에서 외부 observer와 정확한 PID로 별도 검증했다.

## 1차 로컬 후보 (마지막 Term 수정 전)

`dedicated-build-10.log`의 UI/model 47와 native 40이 통과했다. native의 추가 1개는
실제 UiNode→measured-text request에서 상세 본문 clip의 보존을 검사한다.
최종 앱 SHA256은 `662a04be83b06ca844c703e7976205220bdaffdbb5319ec5112d7d74bd3e50c6`이다.
이 빌드로 `final-round-1..5`가 각각 표시/복원 29조건, 종료 7조건, 기존 lifecycle 변형,
독립 허브/병렬/재시작 및 provider/model/task UI를 모두 통과했다. 회차마다 5개 실제 AppKit 실행이며
각 receipt의 동일 앱 SHA를 대조했다. UI task detail의 최종 PNG에서 workspace 제목과 본문이 겹치지 않는다.

`final-real-claude-codex`, `final-real-codex-claude`는 fixture가 아닌 실제 모델 호출이다.
MCP agent_self/agents_list, 요청/응답 메시지, hub_submit, pane 입력/capture, hub_complete와
native settlement 및 proof 파일을 확인했다. `final-persistence`는 두 창의 정상 Quit/복원,
`final-resize`는 80×24/100×30/60×12/120×40 grid 변형의 kernel PTY/capture 정합과 독립 hub/queue 복원까지 검사한다.
실제 모델명/사용량은 각 원시 provider log를 보존하며 일반 fixture 결과와 섞지 않는다.

전체 AppHostABI·활성 CI와 최종 merge 상태는 PR에서 별도로 확인한다. 이 기록은 로컬 후보 증거이며
배포 서명/설치를 뜻하지 않는다. 새 채팅 UI/ACP는 사용자 요청대로 범위에 포함하지 않았다.

초기 CI의 Linux 제품 테스트 6,348개는 통과했고 `check-doc-line-refs`만 실패했다.
`moveTab`에 대한 기존 문서 좌표가 32줄 이동한 것이 원인이었다. `docs/sidebar-groups.md`의
숫자 좌표만 제거하고 파일/심볼 참조는 유지했으며, 의도적으로 사라진 좌표 1건을 판정 재고
4→3에 같은 변경으로 반영했다. 대조군 포함 문서 검사 4개가 로컬에서 통과했다. 제품 소스는 바뀌지 않았다.

## CI의 기존 PTY oracle 경쟁

두 번째 CI의 UI/일반/전체 AppSession 검사와 다른 native shard는 통과했으나 native 2/3의
`PTS06`이 `MissingProbeOutput`으로 실패했다. 해당 PTY 제품 소스와 기존 검사는 main과 동일했다.
실패 로그는 `ci-native-145985321839.log`에 보존했다. stderr를 닫는 case라 누락된 토큰은 기록되지 않았다.

별도 fork-parent pause로 같은 오류를 Debug/Fast 각각 재현했다. 종료 전 별도 파일의 자식 관측은
`tty=[1,1,1]`, sid/group/foreground=1, grid=91×27, px=819×459, extra FD=0, flush=[0,0]였다.
이 값이 정상인 상태에서도 종료 후 수집 결과가 비었다. 부모가 보고를 받은 후 C 프로브 종료를 허용하는
READY/ACK protocol로 FD oracle을 그 출력/종료 경쟁에서 분리했다. 기존 측정·종료/reap·FD 복원
단언은 유지하고, 300ms 부모 지연을 포함한 회귀 1개를 추가했다. gate 재고는 의도한 48→49다.
일반 초단명 leader 출력 보존은 별도 미해결 범위로 `pty-operating-model.md`에 기록했으며,
이 PR이 PTY 제품 수집기를 수정했다고 주장하지 않는다. 원본 CI의 정확한 누락 토큰은 확인 불가하다.

이전 main 보관 번들→새 번들의 실제 영속 세션 이관은 `legacy-migration-03`에서 기존 provider
2개의 PID·hub/task ID를 유지한 채 두 작업을 정상 완료했다. 개발 번들의 host target 검증 거절 안내는
`upgrade.png`에 보존했고, 안내 중 `hub.show`의 OverlayBusy를 확인한 다음 Escape로 notice를 닫았다.
이는 같은 host에서의 세션/에이전트 이관 증거이며 서명된 host의 same-PID exec 업그레이드 증거가 아니다.

`pty-report-ack-final-02.log`에서 Debug/Fast 각49와 문서 검사4가 통과했고,
`pty-ack-round-1..5.log`에서 같은 C/Zig source hash의 두 모드49개씩 5회 통과했다.
실패 전의 raw binary/probe 2쌍과 측정 JSON은 `pty-red-capsule`에 보존했다.
이후 반복 성공으로 원본 CI 누락 토큰을 확정하거나 일반 PTY 제품 문제가 고쳐졌다고 주장하지 않는다.

## 마지막 Term 닫기 보정과 최신 로컬 후보

`sole-term-before/cli-sole-term-close.json`은 마지막 Term의 `session.close`가 `closing`을 반환한 뒤
같은 surface/PID를 남기는 실패다. 기존 `.active_term` intent는 Term이 하나면 닫지 않는다.
automation의 Term 종료를 `.term_or_pane`으로 연결해 기존 GUI Cmd+W의 빈 pane/workspace/window
cascade를 재사용했다. 여러 Term이면 지정한 Term만 닫고 문서/브라우저/overlay 보호는 유지한다.

`sole-term-build.log`의 native 40, automation-native 14, CLI/MCP 49/64가 통과했다.
최신 앱 SHA256은 `bbf61e6b40524cf3bb606b581fcf2858ee2e54a0a35b0317c0cf20822e46d160`이다.
`final-v2-round-1..5`의 25개 실제 AppKit 도구 호출이 같은 앱으로 모두 통과했다. 표시/복원29와
CLI/MCP 종료10(마지막 pane Term 두 경로, 다른 창을 보존하는 마지막 Window Term 포함), lifecycle
5변형, 독립 hub/병렬/재시작 및 provider/model/task UI를 각각 대조했다.
`test-automation-close-app.py --last-app`도 영속 keep-alive 설정에서 외부 관찰자로 마지막 Term
자기 종료와 원래 프로세스 소멸을 확인했다. `last-app-terminal-shipped`가 실제 배포할 도구 경로 증거다.

`tools/test-agent-hub-real-ai.py --exchange --persistent --close-target`는 실제 두 provider 방향으로
파일/화면 증거를 만든 뒤 MCP `session_close`로 pane의 유일한 터미널을 닫는다.
`final-v2-real-close-claude-codex`, `final-v2-real-close-codex-claude`가 성공했다. 정확한 명령/Enter
각1회, native capture, session_close→panes_list→hub_complete, 대상 원래 PID 종료 및 worker
native settlement를 확인했다. pane/window/workspace close나 이동/spawn fallback은 허용하지 않았다.
이 증거는 이전 일반 AI 왕복과 구별하며 원시 model/tool log와 `target-closed.json`을 보존한다.

## 최종 검증에서 발견한 공유 inbox 소유권

`final-v3-round-1/parallel`은 정상 Quit 복원 후 대기 작업2의 입력이 거절된 실패다.
앞서 shared client의 ended purge가 `local_invariant_violation`으로 연결을 끊었다.
보관한 바이너리의 주소는 `client_slot.poisonEndedPurgeCorrupt`였고,
진단 후보 `purge-diag-capture-19`와 `purge-source-diag-23`에서 같은 실패를 재현했다.
후자는 `prepareEndedPurgeInventory`의 pending screen batch allocator 비교에서 `InvalidSource`였다.

snapshot/RPC의 임시 allocator로 읽은 sibling batch를 그대로 shared inbox에 남기면
호출이 끝난 뒤에도 그 allocator identity를 가진다. 뒤의 ended purge는 현재 Client allocator와
다르다는 이유로 정상 owner를 손상으로 판정한다. 기존 C1의 event canonicalization이 screen batch에는
적용되지 않은 것이 원인이다. `bufferPendingScreenBatch`에서 shared 보관 전에 stable domain으로
payload를 인수하고, purge의 inventory/commit 검사도 그 canonical domain을 기준으로 한다.
임시 scope가 없는 일반 경로는 payload 복사가 추가되지 않는다.

C1 기존 검사에 stable/scoped sibling, scope 종료 뒤 full commit 준비 및 위조 allocator 거절을
더했다. OOM 전체 fail-index 검사 1개를 추가해 입력 payload 회수·부분 publication 없음·오류를 검증한다.
C1 runtime gate는 Debug/Fast 각21→22, boundary 각1이다. 최초 집중 반례의 양 모드 실패는
`purge-scoped-batch-before.log`, 보정 후 검사는 `purge-canonical-build.log`에 보존했다.
진단용 source/log/bundle도 보존하되 진단 코드는 제품 source에서 제거했다.

별도 UI 반례 `hidden-hubs-scroll-before.log`는 16개의 숨은 허브 설정이 긴 작업 본문의 가상화
시작 위치를 밀어 중간 스크롤에서 본문을 비우는 실패다. 실제 발행한 행 높이로 origin을 계산하고,
현재 UI 검사47 안에서 clipped-visible 본문을 검증한다. 끝부분 존재만 보는 이전 검사를 보완했다.

현재 canonical inbox 보정 빌드의 앱 SHA256은
`8f901e72b28af2edf45a032918ec8a4833f4f5b379b379525411159e12810d3b`이다.
통합 재검증은 `final-v4-round-1..5`, 추가 종료/실제 모델/복원 반복은
`final-v4-extra-receipts.json`으로 구별한다. 이전 실패 회차와 진단 후보를 최종 성공에 합산하지 않는다.
이 문서의 앱 증거는 로컬 검증이며 최종 source commit의 전체 CI/merge 상태는 PR에서 확인한다.
