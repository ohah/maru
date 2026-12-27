# 에이전트 컨트롤 허브

총괄(대화하는 에이전트)과 실행 에이전트들을 묶어 작업 큐로 일을 나눠 맡기는 층이다. 화면은 [작업 목록](task-list.md)이
소유한다 — 총괄과 실행 터미널은 그 목록에 다른 작업과 같은 줄로 뜬다(사용자 결정 2026-12-25 — 사이드바 위에 따로 있던 「에이전트」 칸을 없앴다).
화면에서 시작하는 길은 없다: 「새 작업」 창의 총괄은 이제 열어 둔 터미널들을 아는 [총괄 대화](task-chief.md)다(2026-12-26). 이 층은 `maru hub start` 로 시작한다. 실행용 AI·모델·동시 실행 수·큐·이력은 아래 CLI·MCP 로 다룬다.

허브가 처음 연 총괄·실행 터미널 하나만 있는 화면은 기존 PTY/runtime을 쓰는 전용 화면이다. 일반 워크스페이스 카드·검색·번호 단축키·탭 순환에서
제외한다. `hub show controller|supervisor`와 `hub hide`는 표시만 바꾸며 프로세스·큐·작업 ID를 유지한다. 허브가 붙들고 있는
전용 화면의 Cmd+W도 숨기기다. 이전 일반 워크스페이스가 사라졌으면 다른 일반 화면으로, 하나도 없으면 새 일반 화면을 준비한 뒤
전환한다. 전환 준비 실패는 현재 실행을 끝내지 않는다. 작업 목록의 ✕ 로 닫는 것은 종료라 기존 확인 보호를 거친다.

전용 화면에도 일반 워크스페이스와 같은 pane 탭바가 뜬다(사용자 요청 2026-12-25). ✕는 Cmd+W와 같고,
＋는 Cmd+T와 같이 일반 워크스페이스로 돌아가 거기에 새 터미널을 연다. 끌어 옮길 수 없으므로 손잡이를 그리지 않는다.

**숨기기는 허브가 그 터미널을 지금도 붙들고 있을 때만이다.** 실행이 끝나도 전용 화면 표시는 남는데, 그 터미널은 사용자가
이어서 쓰는 보통 터미널이다 — 표시만 보고 숨기면 아무리 눌러도 안 닫히는 탭이 된다(2026-12-25 제보). 그래서 ✕·Cmd+W·탭
닫기는 **닫힐 터미널**마다 허브의 slot 이 묶여 있는지를 묻는다(`control_agent_hub.holdsTerminal`). 하나라도 묶여 있으면
숨기고, 아니면 일반 터미널과 같이 닫는다(도는 명령이 있으면 확인). 복원 중인 허브는 아직 짝을 찾지 못했으므로 묶인 것으로
본다 — 상태 파일을 읽지 못해 복원이 끝나지 않는 허브의 화면은 작업 목록의 ✕ 로 닫는다. 아래처럼 사용자나 에이전트의 Pane·탭이
더해져 일반 워크스페이스가 된 화면은 숨길 자리가 없으므로, 허브가 붙든 실행이 남아 있어도 보통 닫기처럼 먼저 묻는다.

보던 탭을 닫으면 언제나 일반 워크스페이스로 돌아간다(직전에 보던 것, 없으면 가장 가까운 것). 뒤쪽에 숨어 있는 다른
전용 화면이 이웃이라는 이유로 뜨지 않는다. 전용 화면을 닫았는데 일반 워크스페이스가 하나도 없으면 숨기기처럼 새로 준비한다.

작업 중 만든 Pane과 탭은 일반 워크스페이스에서 다룬다. 전용 화면에서 사용자가 새 탭·분할
단축키를 누르면 이전 워크스페이스로 돌아간다. 이름 변경·그룹 편집 명령은 전용 화면에서
다른 카드에 적용하지 않는다. CLI·MCP로 특정 대상을 지정한 분할·탭 생성·Pane 이동과
에이전트가 여는 브라우저는 대상 Pane과 위치를 유지한다. 전용 화면에 이런 내용이 추가되면
그 트리 전체를 일반 워크스페이스로 표시한다. 카드·검색·탭 막대·번호 단축키·순환·닫기 보호가
적용되고, 다른 탭을 닫거나 실행 기록을 다시 열어도 카드가 사라지지 않는다. 이때 `hub hide`는
`hidden=false`를 돌려준다. 백그라운드 실행 시작과 자동화로 다른 터미널 하나를 닫는 동작은
사용자가 입력 중인 터미널의 조합과 복귀 위치를 유지한다. 입력기가 전환을 거절하면 분할·생성 요청은
트리를 바꾸기 전에 실패한다. 파일 일괄 편집이 포커스를 옮기지 않고 문서를 추가해도 카드를 표시한다.

workspace v1의 선택적 `agent-view-hub`/`agent-view-role`과 `agent-return-tab`은 표시 복원용이다.
전용 화면에는 `tab` 줄에, 일반 워크스페이스 안의 실행 기록에는 해당 터미널의 `surface` 줄에
허브와 역할을 기록한다. 예전 저장본에 여러 Pane·탭과 전용 화면 표시가 함께 있으면 워크스페이스를
보이게 복원한다. 활성 탭을 실행 주체로 추측하지 않고 재연결로 확인된 터미널만 기록에 연결한다.
이 값만으로 agent 권한이나 종료 대상을 얻지 못한다. 권한·실행 종료는 기존 kernel/runtime proof를
사용한다. CLI `workspaces list`는 기존 index 계약을 유지하고 `category=agent|service|workspace`를 추가한다(`service` 는 [서비스 화면](service-views.md)).

## 실행

컨트롤 시작은 선택한 provider의 대화형 CLI를 열고 총괄을 작업 대기 상태로 둔다. 사용자는 그 터미널에서
컨트롤과 대화한다. 컨트롤은 사용자 응대·조회·계획·요약을 담당하고 실제 작업은 모두 작업 큐로 위임한다. 코드 작성·파일 수정·셸 명령·브라우저 조작도 작업 에이전트가 수행한다.
총괄은 작업마다 비대화형 `codex exec` 또는 `claude --print`를 실행한다. 작업별 prompt에는
작업 ID와 요청 전체가 포함된다. 실행 자체와 provider 준비 완료는 별개이며 UI는 CLI 실행 상태를 표시한다.

`maru hub provider`로 각 역할의 다음 실행 provider를 고른다. 두 역할의 초기
선택은 Claude다. 실행·시작 중인 컨트롤이나 대기·실행 중인 총괄의 선택은 잠긴다. 중지와 실제
종료를 확인한 뒤 다시 선택한다. 실패 뒤 다시 선택하면 새 실행을 기다리는 상태로 돌아간다.

컨트롤과 총괄의 선택은 독립적이다. 컨트롤을 시작해도 총괄의 선택을 덮어쓰지 않는다.
예를 들어 컨트롤만 Codex로 고르면 총괄의 기본 선택은 Claude로 유지된다. CLI에서 provider를 생략하면 해당
역할의 현재 선택을 사용하며, 앱의 첫 선택은 Claude다. 선택은 창별 허브 상태에 저장되어 세션 복원 후에도 유지된다.

```sh
maru hub start supervisor --provider claude
maru hub start controller --provider claude
maru hub status
maru hub task 1
maru hub cancel 1
maru hub forget 1
maru hub stop supervisor
```

Codex의 `-c mcp_servers.maru_hub.*`와 Claude의 `--mcp-config`는 해당 실행에만
`maru mcp` 연결을 전달한다. 전역 provider 설정·인증·권한 설정은 덮어쓰지 않는다.
MCP 자식의 환경 필터링을 고려해 작업 ID·incarnation과 발견 경로는 각 서버의 `env`로
명시하고 Codex의 `env_vars`로 pane selector를 전달한다. Codex의
[공식 STDIO 계약](https://developers.openai.com/codex/mcp/)을 따른다.
관리되는 Claude·Codex의 위험 모드 기본값은 각각 `agent.claude-dangerous-mode`와
`agent.codex-dangerous-mode`로 설정한다. 둘 다 기본 true이며 다음 실행부터 적용된다.
Claude는 `--dangerously-skip-permissions`, Codex는 `--dangerously-bypass-approvals-and-sandbox`를
해당 호출에만 전달한다. false면 이 플래그를 생략하고 provider의 기존 승인·샌드박스 설정을 따른다.
대화 역할도 이 선택을 사용한다. 사용자 선택에 따라 위임은 controller 지침과 Maru API의
`DelegationRequired` 검증으로 적용하며, provider의 직접 셸·파일 도구를 OS 수준에서 봉쇄하는
계약은 아니다. worker에게만 위험 모드를 강제하거나 대화를 몰래 읽기 전용으로 바꾸지 않는다.

GUI에서 실행 파일을 찾는 경로는 기존 재개와 같은 설정된 로그인 셸이다. 위험 모드 설정과 Maru의 자동 허용은 별개이며, Maru의 출처·incarnation·lease 검증은 항상 유지한다.

## 작업과 권한

CLI `hub` 명령과 MCP `hub_*` 도구는 같은 registry·전송·검증을 쓴다.
`hub.submit`은 현재 컨트롤만, `hub.complete`는 현재 작업의 총괄만 호출할 수 있다.
보관 중인 같은 컨트롤의 동일 key·동일 내용 재전송은 같은 작업 ID를 돌려주며 내용이 바뀌면 거부한다.
대기열·문자열 상한은 `src/session/agent_hub.zig`가 소유한다. 컨트롤 또는 사용자는 완료 작업을
`hub forget`으로 정리할 수 있다. 정리하면 해당 key의 중복 방지 기록도 함께 없어진다.

총괄은 허브의 동시 실행 수까지 작업별 worker를 실행한다. `targets`가 가리키는 실제 pane이
서로 다를 때만 병렬로 실행한다. 같은 pane의 여러 Term은 같은 자원을 사용하며, 허브가 달라도
같은 자원에는 동시에 쓰지 못한다. 대상이 없는 작업과 앱·창·워크스페이스·레이아웃 변경은 앱 전체를
배타적으로 사용한다. pane 전용 작업은 명시한 pane의 입력·키·focus·닫기·Term 생성/이름 변경만
사용한다. 기존 browser의 탐색·스크립트·클릭·입력·스크롤 등 target 작업도 같은 pane 경계를
사용한다. 새 browser 생성·공유 저장소·권한·네트워크 정책과 구조 변경은 대상 ID가 있어도 배타 작업으로 요청한다.
완료 보고는 결과를 보존하고 이후 변경을 막지만, 해당 자원은 native 측의 종료 관측 후에 해제한다. 취소는 새 변경을 즉시 막고 Ctrl+C를 전달하며
실행 슬롯은 실제 종료까지 유지한다. 컨트롤이 끝나도 사용자는 작업을 취소할 수 있다.
`hub task`의 `settled`가 true인 뒤 결과를 확정하고 정리한다.

역할은 요청의 문자열이나 환경변수가 부여하지 않는다. 앱이 띄운 정확한 surface와 incarnation을
기존 OS pane 출처 확인에 결합한다. 총괄의 CLI·MCP는 상속한 `MARU_HUB_TASK`와
`MARU_HUB_INCARNATION`을 요청의 `maru_hub`에 싣는다. task 0은 관리되는 컨트롤 표시다.
기존 일반 pane의 자동 허용은 유지한다. 관리되는 컨트롤의 직접 변경과 오래된 작업의 변경은
거부하고, AppKit/브라우저 대기열도 실제 실행 직전에 다시 검사한다.

## 수명

각 허브는 독립적인 역할·설정·작업 큐·이력을 가지며 한 창이 여러 허브를 소유할 수 있다.
사이드바에서 허브를 선택하면 그 허브의 설정과 작업을 다룬다. 선택은 관리 에이전트의 신원을
바꾸지 않는다. 에이전트는 실제 출처에 연결된 자기 허브만 변경하며, 명시적인 다른 hub ID로
권한을 넘길 수 없다. 역할 시작·열기·중지는 소유 창에서 한다.
사용자의 Pane·워크스페이스·수동 입력과 기존 닫기 보호는 유지한다.

창별 허브 ID, provider/model, 작업 큐와 이력은 workspace/허브 저장 계약으로 영속화한다.
복원은 저장된 surface 번호가 아니라 실제 host/runtime 재연결과 프로세스 신원 확인을 따른다.
확인되지 않은 실행은 중복 실행하지 않는다. 자세한 저장 경계는 [완료 계획](plans/agent-hub-completion.md)을 따른다.

## 창 이동과 중지

현재 관리 역할의 workspace를 다른 창으로 옮기면 같은 허브 객체의 소유권을 함께 넘긴다.
큐, 작업 ID, writer lease와 저장 잠금은 유지된다. 전체 창 병합/마지막 workspace 이동은
역할 터미널이 없어도 설정과 이력을 넘긴다. 일반 workspace의 부분 이동은 허브를 넘기지 않는다.
목적지에 독립 설정·이력·실행이 있어도 각각의 허브를 유지하면서 함께 관리한다. 서로 다른 허브의
작업 ID를 다시 부여하거나 큐를 합치지 않는다. 기본값의 미사용 허브만 대체할 수 있으며,
이동 준비의 메모리 확보가 실패하면 기존 소유권과 물리 트리를 유지한다.

중지는 정확한 에이전트 Term을 기존 에이전트 행 닫기 경로로 닫는다. 마지막 Term이면 pane,
마지막 pane이면 workspace까지 닫는다. GUI 종료 확인 취소는 실행 lease를 해제하지 않는다.
명시적 CLI/MCP `hub.stop` 및 session/pane/workspace close는 running-job modal을 만들지 않는다.
`session.close`는 마지막 Term일 때 GUI Cmd+W와 같은 빈 pane→workspace→window cascade를 따른다.
여러 Term이 있는 pane에서는 지정한 Term만 닫는다.
미저장 문서·브라우저 확인·다른 overlay·미확정 상태는 `UnsavedChanges`, `BrowserConfirmationRequired`,
`OverlayBusy`, `CloseStatePending` 등의 비성공 결과로 보존한다. 다른 대상의 확인창을 자동 수락하지 않는다.
복원 중 신원 확인 전 역할 종료는 `RecoveryPending`으로 거절한다. 종료 요청만으로 lease를 해제하지 않고
실제 native exit까지 기다린다. 자기 pane을 닫는 호출자는 응답 전에 끝날 수 있으므로 외부 observer로 확인한다.
종료 판정은 그 Term을 소유한 backend의 PID와 kernel 시작 시각을 사용하므로 첫 MCP 호출 전에도
host-backed 프로세스를 추적한다. Pane 삭제만으로 살아 있는 writer의 자리를 풀지 않는다.

진행과 검증 상태는 [구현 계획](plans/agent-control-hub.md)과 [완료 계획](plans/agent-hub-completion.md), 경계는
[컨트롤 플레인](control-plane.md)과 [보안 계약](control-plane-security.md)을 따른다.

## 병렬 설정과 큐 관리

```sh
maru hub list
maru hub controls
maru hub create
maru hub select --hub <UUID>
maru hub configure --hub <UUID> --concurrency 2
maru hub submit --key example --title Example --prompt 'Inspect the target' --targets '[123]' --priority 10
maru hub priority 1 --priority 20
maru hub reorder 1 --before 2
maru hub targets 1 --targets '[456]'
```

`targets`는 `panes list`/`sessions list`로 확인한 실제 surface ID의 JSON 배열이다. 빈 배열은 배타 작업이다.
동시 실행 수를 낮춰도 이미 실행 중인 worker를 죽이거나 잠금을 해제하지 않는다. 우선순위는 높은 값부터,
같은 값은 큐 순서대로 실행한다. 순서 변경은 목적 작업의 우선순위에 합류하며 tail 이동은 가장 낮은
우선순위에 합류한다. 실행 중인 작업의 우선순위·대상·순서를 바꿀 수 없다.

workspace의 `agent-hub`은 선택된 허브, 추가 `agent-hubs`는 창이 소유한 독립 허브 목록이다.
각 허브의 private store와 작업 번호는 유지한다. 실행 중 자원은 GUI epoch와 실제 pane에 연결한다.
재시작 때는 저장된 숫자 대신 검증한 host/runtime anchor로 pane을 재연결한다. 대상 확인이 안 된 대기
작업은 자동 실행하지 않으며 `hub targets`로 명시적으로 다시 지정한다. 실행 중 신원 불명인 worker는
종료 증명이 있을 때까지 충돌을 보수적으로 유지한다.

## 로그인 셸

macOS hub 실행과 기존 provider 세션 재개는 `src/agent_shell`의 공통 실행 계획을 사용한다.
지원하는 셸은 bash/zsh/sh/dash/ksh, fish, csh/tcsh, Nushell, Unix PowerShell이다. PowerShell의
process replacement는 7.3 이상을 요구한다. provider 인자는 일시 환경 변수로 전달해 셸 내부 인자에
옮긴 뒤 환경에서 제거한다. prompt·개행·인용부호를 셸 코드에 보간하지 않는다.
csh/tcsh는 로그인 `-l`의 단독 옵션 제약을 따르며, `-c` 반복문을 가정하지 않고 고정 `/bin/sh`
helper의 종료 상태와 `&&`로 시작 gate를 보호한다. 구문 근거와 실제 셸 oracle은
[셸 검증 도구](../tools/agent-shells/README.md), 구현/검증 진행은 [병렬 허브 계획](plans/agent-hub-parallel.md)을 따른다.

`hub controls`는 [작업 목록](task-list.md)에 보이는 누름 자리를 읽는다. `intent`(`mode`·`new_task`·`open`·`settle`·`close`·
`settled`), label, 그 줄의 `surface`와 `app click`에 쓰는 content-point 좌표를 낸다. 포인터가 쓰는 것과 같은 트리라 화면에
보이는 것만 나온다. UI가 바뀐 뒤 다시 조회하며, 아직 첫 frame이 없으면 `ViewPending`이다. 클릭의 출처/lease/자원 검증은
그대로 적용한다.
macOS가 비활성 창의 첫 클릭을 창 활성화에만 쓰는 경우에도, 인증된 `app click`이 해당 창의
터미널 뷰로 보내는 이벤트는 한 번에 전달한다. 실제 마우스와 다른 창의 이벤트는 기존 동작을 유지한다.

`hub status`의 `supervisor.phase`는 모든 worker의 상태를 합산한다. `workers`는 개별
worker의 phase, task, 현재 검증된 surface를 제공한다. 첫 worker가 먼저 종료되어도 다른 worker가
실행 중이면 총괄은 실행 중으로 표시하고 Open은 살아 있는 worker를 우선한다. 복구 중에는 저장된
surface 숫자를 현재 창의 포커스 대상으로 사용하지 않는다.

복원으로 resource epoch가 갱신돼도 원래 selector의 GUI epoch는 바뀌지 않는다.
`control_agent_hub_scope.refresh`는 그 출처가 과거 이미지이면 이후 모든 재검사에도
host/runtime anchor를 사용한다. 원래 숫자 ID가 현재의 다른 pane에 재사용돼도 새 권한을
만들지 않는다. 반복 복원·취소·retry의 실제 검증은 [초단명 출력/안정성 계획](plans/pty-short-exit-output.md)을 따른다.
