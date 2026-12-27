# 로컬 Slack 봇과 기존 에이전트 pane 연결

Slack 채널, 토큰, 버튼 처리, 사용자 허용 목록은 각자의 로컬 봇이 관리한다. Maru는 사용자가 이미 열어 둔 에이전트 pane을 연결하고, 같은 연결을 CLI와 MCP에서 사용할 수 있게 한다. 첫 적용 대상은 로컬 Frontend Bot의 테크오퍼 분석 버튼이다.

## 연결과 전달

- 사용자가 Maru에서 기존 Claude pane을 선택해 연결한다. 연결에는 현재 Maru 인스턴스와 pane의 수명, 확인된 Claude 세션 ID를 묶는다. pane이 닫히거나 다른 Claude 세션으로 전환되면 다시 연결한다.
- 봇은 기존 Slack 사용자 허용 목록과 원본 버튼의 채널·메시지·티켓 일치를 확인한 뒤 로컬 CLI로 요청한다. Maru는 연결 ID, 요청 ID, 티켓 링크를 받는다. CLI와 MCP는 같은 요청 검증과 전달 경로를 사용한다.
- 입력 권한은 Maru에서 활성화한 연결과 티켓 분석 액션에 부여한다. 연결할 때 만든 자격 증명은 로컬에 보관하고, Slack 토큰은 봇에 둔다. 자격 증명과 티켓 내용은 로그에 기록하지 않는다.
- 대기 중인 Claude 세션에 마루가 구성한 분석 프롬프트를 제출한다. 응답 중에는 요청을 대기 상태로 두고, 제출 직전에 세션의 동일성과 입력 가능 상태를 다시 확인한다. 연결이 해제되거나 세션이 종료되면 대기 요청을 취소한다.
- 봇은 같은 티켓 버튼의 재전송에 동일한 요청 ID를 사용한다. Maru는 접수와 제출을 구분해 상태를 반환한다. 봇은 접수가 확인된 후 버튼 UI를 갱신한다.

## 구현과 검증

1. 기존 에이전트 세션 식별과 macOS 입력 경로에 연결 수명 및 요청 처리를 배선한다.
2. CLI와 MCP에 연결 조회, 요청 제출, 상태 조회를 배선한다.
3. 로컬 봇의 분석 시작 분기를 연결하고, 분석 안 함과 다른 종류의 버튼을 점검한다.
4. 테스트용 Claude 세션에서 올바른 pane만 사용되는지 검증한다. 요청 중복, 작업 중 대기, 세션 종료, 다른 Claude 세션으로 전환, 마루 재시작, 허용 목록 밖의 클릭을 확인한다.

Maru 쪽은 `tools/test-slack-ticket-app.py`가 진짜 앱과 CLI, 가짜 Claude로 검사한다. 실제 Slack 버튼과 실행 중인 Claude 세션을 연결하는 통합 검증은 별도로 기록한다.

## macOS 로컬 설정

1. 연결할 Claude 세션 안에서 `maru slack bind`를 실행한다. 예를 들어 Claude의 셸 명령이나 그 세션에 연결한 `slack_bind` MCP 도구를 사용한다. 결과의 `token`은 로컬 봇이 보관한다.
2. 봇은 기존 Slack 허용 목록 검사를 통과한 버튼에 대해 `MARU_SLACK_PANE_TOKEN` 환경 변수로 연결 토큰을 넘기고 `maru slack submit <request-id> <notion-url>`을 실행한다. 요청 ID는 Slack 재전송에도 동일해야 한다. 입력 URL은 `https://app.notion.com/p/` 형식이다.
3. 같은 환경에서 `maru slack status <request-id>`로 `pending`, `submitted`, `cancelled`를 조회한다. MCP에서는 `slack_submit`과 `slack_status`가 동일한 인자를 받으며, 외부 클라이언트는 `token`을 전달한다. `submitted`는 터미널 입력 큐에 접수됐다는 뜻이다.
4. 연결한 pane 안에서 `maru slack revoke` 또는 `slack_revoke`로 해제한다. 연결은 앱 인스턴스당 하나이며, 마루를 재시작하거나 Claude 세션이 바뀌면 다시 연결한다. 티켓은 연결한 Claude가 쉬고 있고 쓰던 글, 조합 중인 글자, 답을 기다리는 물음이 없을 때 한 장씩 들어간다([총괄 대화](../task-chief.md)의 전달과 같은 판정). 5분 안에 넣지 못하면 `cancelled`가 된다. 접수 기록은 최근 256건을 보관한다.
5. 연결할 수 있는 것은 이 Mac의 터미널에서 바로 실행한 Claude다. SSH나 tmux 안의 Claude, Maru 훅이 대화 ID를 아직 알리지 않은 Claude는 `SlackTargetUnavailable`로 거절한다.

테크오퍼 봇은 로컬 설정의 `maruPaneToken`을 사용한다. 별도 빌드를 설치한 경우 `maruBin`에 그 CLI의 절대 경로를 둘 수 있다.
