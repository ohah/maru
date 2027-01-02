# 헥사고날 전환 계획

상태: 미착수. HX0부터 시작한다.

## 결정

사용자 결정(2027-01-02): 앱 전체를 헥사고날 구조(포트와 어댑터)로 바꾼다. 목적은 유지보수다. 작업 기능 하나로 시범 적용하자는 제안이 먼저 있었고,
사용자가 전면 전환으로 넓혔다. 작업 기능은 첫 단계로 남는다.

이 결정은 [분해 계획](app-session-decomposition.md) §4의 2026-10 결정 가운데 「배선·허브도 `platform/macos`에 둔다」를 대신한다. 편집 판정을 L2로 옮기는
단계([편집기 계획](native-editor.md))는 그대로 유효하고 HX7이 이어받는다.

이식은 목적이 아니라 따라오는 결과다. Windows나 모바일에 기능을 새로 붙이는 일은 이 계획의 범위가 아니다.

## 지금 구조

2027-01-02, `b65563e42`에서 쟀다. 제품 줄은 최상위 `test` 블록을 뺀 줄이고, 정규식으로 센 값이라 실제와 조금 다를 수 있다.

안쪽은 이미 헥사고날에 가깝다. `src/terminal`·`src/renderer`·`src/session`·`src/chrome`은 OS 코드를 import하지 못하고
`tests/boundary/imports.zig`가 이를 강제한다. `PtyIo`·`InputOwner`·`TermRuntimeBackend`는 이미 포트 모양이다.

빠진 것은 응용 계층이다. 「무엇을 언제 할지」 정하는 코드가 macOS 어댑터인 `AppSession`에 모여 있다.

| 항목 | 값 |
|---|---|
| `AppSession` 구조체 | 20,613줄, 필드 858개, 메서드 574개 |
| 기능 파일(`app_session/**`)에서 `*AppSession`을 적은 자리 | 3,053곳 |
| `app_session/**` 파일 사이의 import | 863개, 서로 import하는 쌍 190개 |
| `app_session.zig` 제품 코드 중 OS를 직접 부르는 줄 | 약 31,000줄 중 153줄 |
| 2026-10-01 이후 `src` 커밋 중 `app_session.zig`를 건드린 것 | 1,131개 중 402개(36%) |

OS 코드는 적다. 유지보수를 어렵게 하는 것은 모든 기능이 `*AppSession` 하나를 함께 쓰는 점이다.

### 앞선 시도에서 배운 것

[분해 계획](app-session-decomposition.md) §6a의 기록이 이 계획의 순서를 정한다.

- F 시리즈는 함수를 파일로 옮겼지만 데이터는 `AppSession`에 그대로 두었다. 걷어낸 것은 17,382줄인데 6주 만에 38,960줄이 다시 붙었다.
  그래서 이번에는 상태를 먼저 가르고 파일은 마지막에 옮긴다.
- `git_` 필드 12개를 하위 구조체로 묶어 본 실험은 478줄·9파일이 바뀌었고 `pub`은 늘지 않았다. 이름 앞머리는 경계가 아니었고, 소스를 글자로 읽는
  판정자 하나가 깨졌다. 그래서 경계는 참조로 정하고, 깨지는 판정자를 단계마다 센다.
- 사전 추정은 세 번 빗나갔다. 그래서 각 단계는 작은 조각을 실제로 옮겨 본 뒤 나머지 크기를 정한다.

## 목표 구조

| 헥사고날 용어 | maru의 자리 | 하는 일 |
|---|---|---|
| 도메인 | `src/session`·`src/terminal` | 규칙과 모델. 지금 그대로다 |
| 화면 모델 | `src/chrome`·`src/renderer` | 그릴 것과 누를 자리. 지금 그대로다 |
| 응용 | `src/app/feature/<기능>/` (새로 만든다) | 기능의 상태와 흐름. 포트만 부른다 |
| 포트 | `src/app/port/` (새로 만든다) | 응용이 바깥에 바라는 일을 적은 인터페이스 |
| 들어오는 어댑터 | `app_host_abi.zig`, Swift host, `control_*.zig` | 클릭·키·CLI·MCP 요청을 기능 호출로 바꾼다 |
| 나가는 어댑터 | `git_backend.zig`·`format_process.zig`·CoreText·세션 호스트 클라이언트 등 | 포트를 실제 OS 호출로 구현한다 |
| 조립 | `AppSession` | 기능과 어댑터를 만들어 잇는다. 기능의 상태와 정책은 갖지 않는다 |

`src/app`에 지금 있는 공통 런타임(`live_pty.zig`·`runtime.zig` 등)은 자리를 옮기지 않는다.

### 규칙

1. **의존은 안쪽으로만 향한다.** `src/app/feature`와 `src/app/port`는 `platform`·`pty`를 import하지 않고 `std.c`·`std.posix`·`extern`을 쓰지 않는다.
2. **기능은 자기 상태와 포트만 받는다.** `*AppSession`·`Term`·`Pane`·`Tab`을 받지 않는다. 이 세 타입은 macOS 쪽 `TermRuntime`에 묶여 있으므로, 터미널은
   번호(`u64`)로 가리키고 내용은 포트가 준 값으로 읽는다.
3. **기능끼리 import하지 않는다.** 다른 기능이 필요하면 쓰는 쪽이 포트를 정하고 `AppSession`이 잇는다. 서로 import하는 190쌍을 없애는 규칙이다.
4. **포트는 필요할 때만 만든다.** 테스트에서 가짜로 바꿔야 하거나 구현이 둘 이상일 때다. 파일은 `std.Io`를 그대로 받는다(이미 주입되는 인터페이스다).
   시각은 포트가 아니라 인자로 받는다.
5. **자주 도는 길에는 함수 포인터를 넣지 않는다.** 바이트·셀·행마다 도는 파서·렌더·PTY 읽기는 지금처럼 직접 부르거나 `comptime`으로 잇는다.
   포트는 사용자 동작과 tick마다 정해진 횟수만 부르는 자리에 쓴다.
6. **기능 코드는 메인 스레드에서만 돈다.** 오래 걸리는 일은 포트가 작업 번호를 돌려주고 기능이 tick에서 결과를 가져간다
   (`format_process.start`·`take`와 같은 모양).
7. **옛 길을 남기지 않는다.** 기능을 옮기는 커밋에서 `app_session` 쪽 파일과 호출 자리를 함께 걷어낸다.
8. **그리기는 값으로 돌려준다.** 기능은 `src/chrome`의 입력값과 「다시 그려야 한다」만 내고, 글자 측정과 Metal 변환은 어댑터가 한다.

포트의 모양은 `TermRuntimeBackend`를 따른다(`ctx`와 함수 표). 이름은 OS가 아니라 기능의 말로 짓는다. 기능이 갈라서 다뤄야 하는 실패는 정해진 오류 집합으로
적고, 돌려준 메모리를 누가 해제하는지 주석에 적는다.

## 기능 하나를 옮기는 순서

모든 단계가 같은 순서를 따른다. 파일 이동은 마지막이다.

1. **상태를 모은다.** `AppSession` 필드, 파일의 전역 `var`, `Term`에 얹어 둔 필드 가운데 그 기능의 것을 참조로 골라 기능의 상태 구조체로 묶는다.
   앱 전체에 하나인 것과 창마다 있는 것을 가른다.
2. **포트를 정한다.** 기능이 바깥으로 부르는 것을 모두 적고 포트로 묶는다. macOS 구현은 기존 함수를 부르기만 한다.
3. **제자리에서 끊는다.** 그 자리에서 `*AppSession`을 상태와 포트로 바꾼다. 남은 `*AppSession`이 0이 될 때까지 반복한다.
4. **옮긴다.** 폴더째 `src/app/feature/`로 옮기고 부르는 쪽을 같은 커밋에서 바꾼다. 경계 검사 대상에 넣는다.
5. **시험을 더한다.** 가짜 포트로 도는 시험을 기능 폴더에 쓴다. 허브에 있는 기존 시험은 그대로 두어 동작이 바뀌지 않았음을 지킨다.

4번이 마지막인 까닭은 빌드 제약이다. 한 파일이 두 모듈에 걸리면 컴파일되지 않으므로, 서로 import하는 파일은 한꺼번에 옮겨야 한다.

## 단계

`app_session/` 바로 아래의 65개 파일과 `editor/`의 90개 파일을 빠짐없이 나눴다. 줄 수는 제품 줄이다. 순서는 결합이 적고 자주 바뀌는 것부터다.

| 단계 | 대상 | 파일 | 줄 | 상태 |
|---|---|---|---|---|
| HX0 | 계약·경계 검사·측정 도구 | — | — | 미착수 |
| HX1 | 작업: `task_*`·`project_view`·`lead_menu`·`json_store` | 15 | 7,303 | 미착수 |
| HX2 | 소스 컨트롤: `git`·`scm_dock`·`review_pane`·`scm_commit_ime` | 4 | 6,947 | 미착수 |
| HX3 | 에이전트와 원격: `agent`·`agent_view`·`remote_agent`·`past_sessions` | 4 | 4,612 | 미착수 |
| HX4 | 파일 패널과 트리: `file_panel`·`file_tree_dock` | 2 | 6,191 | 미착수 |
| HX5 | 웹과 서비스 화면: `web`·`service_view` | 2 | 4,449 | 미착수 |
| HX6 | 설정·사이드바·알림·상태줄·찾기·도크 틀·검사기와 그 입력기 | 21 | 13,324 | 미착수 |
| HX7 | 편집기: `editor/**`, `editor_ime`·`editor_preedit_view`와 고르기 창 입력기 넷 | 96 | 46,408 | 미착수 |
| HX8 | 터미널과 허브: `tab`·`pane`·`term`·`input`·`scroll`·`workspace`·`tab_transfer`·`session_host_window`·`chrome_ime`·`field_ime`, `AppSession` 본체 | 11 | 11,611 + 본체 | 미착수 |
| HX9 | 세션 호스트: `platform/macos/session_host/**` | 410 | 265,751 | 미착수 |

HX7의 줄 수에는 판정자 파일이 섞여 있다. `debug_fixtures.zig`(2,252줄)는 시험 지원 코드라 해당 기능을 따라 나눈다.

### HX0 — 계약과 검사

- [레이어링](../layering-and-portability.md) §2·§3.3, [Facade 계약](../facade-contracts.md), [파일 구조](../project-structure.md)에 응용 계층과 위 규칙을 적는다.
- `tests/boundary/imports.zig`에 `src/app/feature`와 `src/app/port`의 규칙 1·3을 넣는다. 지금 `src/app`에는 import 규칙이 없다.
  일부러 어긴 예시로 검사가 실제로 잡는지 확인한다.
- 「완료 기준」의 수를 재는 도구를 `tools/`에 둔다. 이 문서의 값은 일회용 스크립트로 쟀으므로 도구로 다시 재어 기준선을 확정한다.

### HX1 — 작업

작업 기능은 15개 파일이 서로 얽혀 있어(안에서 서로 import하는 쌍 21개) 일부만 떼어 낼 수 없다. 대신 바깥과의 결합은 적은 편이고 OS를 직접 부르는 줄이 거의 없다.

상태는 네 군데에 흩어져 있다.

| 지금 자리 | 내용 | 갈 곳 |
|---|---|---|
| `AppSession` 필드 6개 | 목록·입력창·입력기·총괄 화면·고르기 창·합치기 | 창마다 하나인 상태 |
| 파일 전역 `var` 20개 | 전할 말, 고르는 중인 답, 결과, 부탁, 폴더 예약과 정리, 남은 폴더, 사용량 | 앱에 하나인 상태 |
| `Term.rt`의 작업용 필드 | `task_link`·`restore_orders`·`orders_on_disk`·`notes_*`·`project_changed`·`registered_lead` | 터미널 번호로 찾는, 앱에 하나인 상태 |
| `projects.json`·`schedules.json` 저장소 | 프로젝트와 예약 | 앱에 하나인 상태 |

터미널 번호로 찾게 되면 터미널이 창을 옮겨도 상태를 함께 나를 필요가 없다. `Term.task`(안 본 결과·치움·제목)는 `src/session`의 모델이라 그대로 둔다.

필요한 포트는 지금 부르는 함수에서 뽑았다.

| 포트 | 기능이 바라는 일 | 지금 부르는 것 |
|---|---|---|
| `Terminals` | 새 터미널 열기, 글과 키 보내기, 닫기, 폴더·제목·종료 상태 읽기 | `createTab`·`enqueueInputBytes`·`requestAutomationClose`·`termCwd`·`cwdSourceTerm`·`bracketedPasteFor` |
| `Windows` | 열린 창 훑기, 터미널을 앞으로 가져오기, 저장 요청, 앱이 끝나는 중인지 | `liveWindows`·`activateSurfaceById`·`workspaceChanged`·`appQuitting` |
| `Agents` | 지금 도는 대화와 끝난 대화, 훅 상태 | `liveTalk`·`endedTalk`·`primaryHookSlot`·`transcriptPath` |
| `Jobs` | 자식 프로세스 시작, 결과 가져오기, 포기 | `format_process.start`·`take`·`abandon` |
| `Repo` | 브랜치 읽기, 상태 새로 읽기, 비교 열기 | `git_backend.locate`·`termGitBranch`·`refreshGitStatus`·`openRevDiffTerm` |
| `Trust` | 이 저장소를 믿는지 | `repoTrusted`·`trust_store` |
| `Notices` | 사용자에게 알리기 | `showNoticeKey`·`showNoticeFmt`·`showResponseNotice` |
| `Settings` | 설정 읽기와 바꾸기, 설정 폴더 | `loaded_config`·`markConfigKeyDirty`·`configPath` |

`Repo`와 `Agents`는 HX2·HX3에서 그 기능이 직접 구현한다. 그때까지는 `AppSession`이 기존 함수로 구현한다.

조각은 커밋 단위로 나눈다.

| 조각 | 내용 | 끝난 상태 |
|---|---|---|
| HX1a | 예약 하나로 길을 낸다: `task_schedule`과 `json_store` | 예약을 만들고 고치고 때가 되어 실행하는 시험이 `AppSession` 없이 돈다 |
| HX1b | 상태 모으기 | 작업 파일의 전역 `var`와 `Term.rt`의 작업용 필드가 0개 |
| HX1c | 띄우기와 합치기를 포트로: `task_launch`·`task_merge`·`task_setup`·`task_remote`·`task_leftover` | 이 파일들의 `*AppSession`이 0개 |
| HX1d | 총괄과 화면을 포트로: `task_chief`·`task_project`·`task_usage`·`task_list`·`task_composer`·`project_view`·`lead_menu` | 작업 파일 전체의 `*AppSession`이 343에서 0개 |
| HX1e | `src/app/feature/task/`로 이동, 부르는 쪽 변경, 경계 검사 등록 | `app_session/task_*`가 없다 |

HX1a를 예약으로 고른 까닭은 바깥으로 부르는 것이 적기 때문이다. 시각과 시간대는 인자로, 설정 폴더와 알림은 포트로 받는다. 남는 것은 총괄 깨우기
(`task_chief.wakeQuietly`) 하나인데 `task_chief`는 HX1d에서 끊으므로, 그때까지만 함수 하나로 받고 HX1d에서 직접 부르게 바꾼다.

가짜 포트로 꼭 시험할 흐름은 다섯이다.

- 새 작업을 시작하다 폴더 만들기가 실패한다.
- 입력창에 쓰던 글이 있어 말을 보류했다가, 비면 보낸다.
- 합치기가 충돌한다.
- 예약 시각이 앱이 꺼진 사이에 지났다.
- 앱을 다시 켜서 전하지 못한 말을 복원한다.

### HX2~HX8

각 단계는 착수할 때 이 문서에 상태·포트·조각 표를 HX1과 같은 모양으로 더한다. 지금 아는 것만 적는다.

- **HX2 소스 컨트롤.** `git_backend.zig`는 Windows host(`src/main.zig`)도 쓰므로 구현이 아니라 쓰는 쪽이 둘이다. 필드는 앞선 실험대로 저장소 상태와 `git_ignore_*`로 가른다.
  뒤의 것은 HX4의 트리 소유다.
- **HX3 에이전트와 원격.** HX1이 `AppSession`으로 임시 구현한 `Agents`를 이 기능이 맡는다.
- **HX4 파일 패널과 트리.** `file_panel.zig`가 `AppSession` 필드 100개를 직접 쓴다. 한 번에 옮기지 않고 트리부터 가른다.
- **HX5 웹.** WebKit과 Chromium이라는 구현 둘이 이미 있어 포트 경계가 분명하다.
- **HX6 설정과 창 둘레.** 여러 기능의 `Settings`·`Notices`를 실제 기능으로 바꾼다. 입력기 파일들은 공통 입력기 모델 하나로 모을 수 있는지 먼저 잰다.
- **HX7 편집기.** tree-sitter를 쓰는 코드는 `maru` 모듈에 들어갈 수 없다(`build.zig`가 일부러 나눴다). 구문 결과를 포트로 받을지 새 모듈을 둘지는 착수 때 사용자와 정한다.
  `editor/mod.zig`는 제품 18,029줄이라 이 단계 안에서 다시 나눈다.
- **HX8 터미널과 허브.** `tick`·`mouse`·`handleKeyEvent`는 모든 기능을 지나간다. 앞 단계가 끝나 각 기능이 자기 입력과 tick을 받게 된 뒤에야 순서만 정하는 코드로 줄일 수 있다.

### HX9 — 세션 호스트

가장 크지만 앞 단계와 독립이다. 410개 파일 중 302개에는 OS를 직접 부르는 줄이 없었고, 183개(46,117줄)는 릴리스 검증 도구다. 따라서 세 덩어리로 나뉜다.

- 프로토콜과 상태 기계: OS와 무관한 자리로 옮긴다.
- 소켓·프로세스·kqueue: 어댑터로 남긴다.
- 릴리스 도구: 앱 코드와 분리한다.

[영속 세션 호스트](../persistent-session-host.md)의 소유권·수명 계약이 엄격하므로 착수 전에 별도 계획을 쓰고 사용자 확인을 받는다.

## 완료 기준

유지보수가 쉬워졌는지를 잰다. 줄 수 감소는 목표로 삼지 않는다. 줄은 자리를 옮길 뿐이고, 허브의 시험은 남기 때문이다.

| 잴 것 | 지금 | 전환이 끝났을 때 |
|---|---|---|
| 기능 파일의 `*AppSession` | 3,053곳 | 0곳(조립 코드만 쓴다) |
| 서로 import하는 기능 파일 쌍 | 190쌍 | 기능 사이 0쌍 |
| `AppSession`의 기능 상태 필드 | 858개에 섞여 있음 | 기능마다 하나 |
| 기능 시험 | `AppSession`을 세워야 돈다 | 가짜 포트만으로 돈다 |
| `app_session.zig`를 건드린 커밋 비율 | 36% | 단계마다 기록하고 줄어드는지 본다 |

단계 하나는 다음을 모두 만족해야 끝난다.

- 옮긴 기능의 `*AppSession`과 다른 기능 import가 0이고, 경계 검사가 이를 지킨다.
- `mise run check`가 통과한다. `check-targets`와 macOS 앱 host 컴파일이 여기에 들어 있다.
- `mise run perf`가 [성능 예산](../performance-budget.md) 안이다.
- 실제 앱에서 그 기능의 주요 흐름을 확인했다.
- 기능 문서의 「경계」 절과 [파일 구조](../project-structure.md)가 새 자리를 가리킨다.

### 멈추고 알리는 신호

다음이 보이면 다음 조각으로 넘어가지 않고 사용자에게 알린 뒤 계획을 고친다.

- 포트 하나가 기존 함수를 그대로 늘어놓은 목록이 된다. 경계를 잘못 그은 것이다.
- 기능 두 개가 서로의 포트를 부르지 않고는 일을 마칠 수 없다. 한 기능이거나 도메인 규칙이 빠진 것이다.
- 성능 예산을 넘는다.
- 동작을 바꾸지 않고는 옮길 수 없다. 동작 변경은 옮기기와 다른 커밋으로 가른다.

## 위험

| 위험 | 대응 |
|---|---|
| 소스를 글자로 읽는 판정자가 깨진다. `tests/`에 `src/platform/macos/app_session` 경로를 적은 줄이 188개다 | 옮기기 전후로 실행된 시험 수를 비교하고, 단계마다 고친 판정자 수를 이 문서에 적는다 |
| 동시에 도는 다른 작업과 충돌한다. 원장 충돌도 `app_session.zig`에 몰린다 | 한 번에 한 기능만 옮기고 조각마다 바로 `main`에 올린다 |
| 전환 도중 새 기능이 옛 방식으로 붙는다 | HX0 뒤의 새 기능은 `src/app/feature`에 만든다. 아직 안 옮긴 기능의 수정은 지금 자리에서 한다 |
| 옮기면서 동작이 바뀐다 | 허브의 기존 시험을 그대로 돌린다. 작업 기능을 이름으로 부르는 허브 시험은 39개다 |
| 상태 소유가 바뀌어 창을 닫거나 옮길 때 죽은 것을 가리킨다 | 포인터 대신 번호를 쓰고, 창 닫기·창 이동·앱 종료를 단계마다 시험한다 |

## 하지 않는 것

- 화면·동작·저장 파일·CLI·MCP 계약 변경.
- 파서·렌더러·PTY 읽기의 구조 변경.
- Swift host 재작성. 이미 어댑터이고, 정책이 섞인 곳은 [host 경계 계약](../macos-app-host-boundary.md)대로 고친다.
- 의존성 주입 도구나 공통 이벤트 버스 도입.
