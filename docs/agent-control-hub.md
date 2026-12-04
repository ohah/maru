# 에이전트 컨트롤 허브

사이드바 최상단의 **에이전트 / 워크스페이스** 탭은 일반 워크스페이스 순서와 별개다.
에이전트 화면에는 컨트롤, Pane 총괄과 현재 창의 실제 Pane 목록이 있다. 각 역할의 열기는
그 역할의 터미널을 선택한다. 실행이 끝난 터미널도 자동으로 닫지 않아 출력 내용을 볼 수 있다.
중지는 일반 터미널 닫기 보호를 사용한다. 새 UI의 배치·paint·hit-test·창 이동 제외 판정은
하나의 published UiNode 트리를 사용한다.

## 실행

컨트롤 시작은 선택한 provider의 대화형 CLI를 열고 총괄을 작업 대기 상태로 둔다. 사용자는 그 터미널에서
컨트롤과 대화한다. 컨트롤은 조회·계획·요약을 담당하고 Pane 변경은 작업 큐로 전달한다.
총괄은 작업마다 비대화형 `codex exec` 또는 `claude --print`를 실행한다. 작업별 prompt에는
작업 ID와 요청 전체가 포함된다. 실행 자체와 provider 준비 완료는 별개이며 UI는 CLI 실행 상태를 표시한다.

각 역할 카드의 **Claude / Codex** 버튼으로 다음 실행의 provider를 고른다. 두 역할의 초기
선택은 Claude다. 실행·시작 중인 컨트롤이나 대기·실행 중인 총괄의 선택은 잠긴다. 중지와 실제
종료를 확인한 뒤 다시 선택한다. 바꾸는 즉시 같은 카드의 provider 표시와 선택 상태가 갱신된다. 실패 뒤 다시 선택하면
새 실행을 기다리는 상태로 돌아간다.

컨트롤과 총괄의 선택은 독립적이다. 컨트롤을 시작해도 총괄의 선택을 덮어쓰지 않는다.
예를 들어 컨트롤만 Codex로 고르면 총괄의 기본 선택은 Claude로 유지된다. CLI에서 provider를 생략하면 해당
역할의 현재 선택을 사용하며, 앱의 첫 선택은 Claude다. 선택은 현재 허브 수명 동안 유지된다.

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
GUI에서 실행 파일을 찾는 경로는 기존 재개와 같은 설정된 로그인 셸이다. provider의 자체
승인 정책은 그대로이며 Maru의 자동 허용과 별개다.

## 작업과 권한

CLI `hub` 명령과 MCP `hub_*` 도구는 같은 registry·전송·검증을 쓴다.
`hub.submit`은 현재 컨트롤만, `hub.complete`는 현재 작업의 총괄만 호출할 수 있다.
보관 중인 같은 컨트롤의 동일 key·동일 내용 재전송은 같은 작업 ID를 돌려주며 내용이 바뀌면 거부한다.
대기열·문자열 상한은 `src/session/agent_hub.zig`가 소유한다. 컨트롤 또는 사용자는 완료 작업을
`hub forget`으로 정리할 수 있다. 정리하면 해당 key의 중복 방지 기록도 함께 없어진다.

총괄은 한 번에 한 작업만 실행한다. 완료 보고는 결과를 보존하고 이후 변경을 막지만,
다음 작업은 native 측의 종료 관측 후에 시작한다. 취소는 새 변경을 즉시 막고 Ctrl+C를 전달하며
실행 슬롯은 실제 종료까지 유지한다. 컨트롤이 끝나도 사용자는 작업을 취소할 수 있다.
`hub task`의 `settled`가 true인 뒤 결과를 확정하고 정리한다.

역할은 요청의 문자열이나 환경변수가 부여하지 않는다. 앱이 띄운 정확한 surface와 incarnation을
기존 OS pane 출처 확인에 결합한다. 총괄의 CLI·MCP는 상속한 `MARU_HUB_TASK`와
`MARU_HUB_INCARNATION`을 요청의 `maru_hub`에 싣는다. task 0은 관리되는 컨트롤 표시다.
기존 일반 pane의 자동 허용은 유지한다. 관리되는 컨트롤의 직접 변경과 오래된 작업의 변경은
거부하고, AppKit/브라우저 대기열도 실제 실행 직전에 다시 검사한다.

## 수명

역할 쌍과 작업 큐는 앱 실행 동안 하나이며 처음 시작한 창이 허브를 소유한다. 다른 창은 상태를
볼 수 있고 자기 창의 Pane 목록을 사용한다. 역할 시작·열기·중지는 소유 창에서 한다.
사용자의 Pane·워크스페이스·수동 입력과 기존 닫기 보호는 유지한다.

작업 큐는 앱 메모리의 실행 큐이며 내구성 있는 작업 이력이 아니다. 앱을 다시 실행했다고
provider나 대기 작업을 자동으로 복제 실행하지 않는다. 기존 영속 PTY와 provider transcript의
복구는 기존 세션 복구 계약을 따른다. 이전 관리 CLI의 task 표시는 남으므로 새 앱에서 역할을
다시 확인받지 못한 호출이 일반 자동 허용으로 바뀌지 않는다.

진행과 검증 상태는 [구현 계획](plans/agent-control-hub.md), 경계는
[컨트롤 플레인](control-plane.md)과 [보안 계약](control-plane-security.md)을 따른다.
