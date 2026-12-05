# 에이전트 병렬 실행·복수 허브·셸 지원

## 사용자 선택과 범위

2026-12-05 사용자 요청과 선택:

- 전용 채팅 UI와 ACP는 제외한다. 외부 Claude/Codex CLI 및 Maru MCP를 유지한다.
- 서로 다른 pane만 병렬 실행한다. 같은 pane의 잠금은 실제 실행 종료까지 유지한다.
- 허브는 설정·작업 ID·이력을 각각 유지하면서 한 창에서 선택해 관리한다. 작업 큐를 물리적으로 합치지 않는다.
- 기존 셸에 csh/tcsh·Nushell·PowerShell을 포함한다. 명령 구문과 로그인 초기화를 실제 실행으로 검증한다.

기존 단일 writer는 앱 전체의 자원별 단일 writer로 바꾼다. 허브가 달라도 같은 pane을 동시에
변경하지 못한다. 대상이 명시되지 않았거나 앱 전체를 바꾸는 작업은 배타 실행한다.
앱/창/워크스페이스 조작을 pane 전용 작업의 권한으로 우회하지 못한다.
이는 Maru 제어 요청의 충돌 방지이며 외부 프로그램의 파일시스템 격리 보장은 아니다.

## 단계와 책임

1. 셸: OS-중립 실행 계획이 셸별 인자·명령 문법을 소유한다. provider argv는 환경 변수로 전달한 뒤
   셸 내부의 인자 배열에 옮기고 환경에서 제거한다. prompt를 셸 코드로 재해석하지 않는다.
   POSIX 구문으로 고정된 gate를 셸별로 만들고 csh의 로그인 전용 `-l` 제약을 반영한다.
   tcsh `-c` 명령 문자열은 `while/end` 반복과 중간 `exit`를 파일 실행처럼 처리하지 않는다.
   따라서 csh 계열은 고정된 `/bin/sh` 대기 helper 뒤의 `&&`로 provider 실행을 보호한다.
   gate 경로는 인자로 전달하며 셸 코드로 보간하지 않는다.
   hub 시작과 기존 provider 세션 재개가 같은 실행 계획을 사용한다.
2. 순수 모델: bounded 복수 worker, 대상 집합, 병렬 수, 큐 우선순위/순서, 개별 취소·종료를 구현한다.
   완료 보고로 잠금을 풀지 않는다. 기존 직렬 작업과 저장 데이터를 계속 읽는다.
3. native 실행: 모든 허브의 자원 충돌을 확인한 뒤 작업을 시작한다. 각 창의 pump 호출당 새 실행은 최대 하나다.
   대기 중 AppKit/browser 작업도 실제 실행 직전에 대상·lease를 다시 검사한다.
4. 복수 허브: 창 이동은 같은 창의 다른 허브를 지우지 않는다. 허브별 ID/store/설정/큐/이력을 보존하고
   왼쪽 영역에서 선택한다. 선택과 허브 목록은 workspace에 저장하며 오래된 단일 허브 파일도 읽는다.
5. CLI·MCP·Metal UI: 같은 작업/허브 선택·병렬 수·우선순위·정렬 계약을 사용한다. provider 기본값은 Claude다.
   모델 선택, 작업 관리, 다른 창 독립 운영과 기존 터미널 복원을 유지한다.

## 저장과 수명

실행 중 대상은 신뢰한 실제 runtime과 연결한다. 저장된 surface 숫자를 새 앱의 권한으로 사용하지 않는다.
신원/대상을 복구하지 못하면 해당 작업을 임의로 실행하지 않으며 UI에서 복구 대기를 구분한다.
허브는 namespace를 유지하므로 같은 작업 번호가 다른 허브에도 존재할 수 있다.
CLI/MCP의 명시적 hub ID와 관리 에이전트의 실제 출처를 결합하고 다른 허브의 권한으로 넘기지 않는다.

## 검증과 예산

시작 gate: 현재 main에서 `test-agent-hub` 32개와 `test-agent-hub-native` 26개 재실행 통과.
변경 전 actual AppKit/PTY/CLI/MCP 이동·중지 회귀도 보존한 동일 소스 바이너리로 확인한다.

대상 중복·허브 간 중복·취소 후 늦은 완료·종료 전 잠금·저장/복원·이동 실패 원자성·ID 충돌·OOM·
셸 주입/빈 인자/개행/한글/경로/시작 파일을 별도 공격 조건으로 검사한다.
실제 앱의 병렬 실행·같은 pane 직렬화·복수 허브 이동/복원과 설치된 셸별 실행을 검사하고
실제 Claude/Codex 수행과 합성 provider의 결정적 테스트를 구분한다.
최종 후보는 적대 조건 20개 이상과 통합 5회 반복, 전체 경계 및 필수 CI를 확인한다.

worker/대상/큐 상한을 두며 프레임마다 무제한 spawn하지 않는다. 대상 충돌 검사는 bounded 배열을 사용한다.
새 worker 시작·gate 게시·저장 횟수와 지연을 측정하고 기존 성능 예산 및 일반 pane 입력을 재검증한다.

## 진행

- [x] 기존 모델/native 회귀 재실행
- [ ] 셸별 실행 계획 및 실제 셸/PTY 검사
- [x] 복수 worker·대상 잠금·우선순위/정렬 모델과 codec (앱 배선은 다음 항목)
- [x] 앱 전체 충돌 검사·CLI/MCP·UI 배선
- [x] 복수 허브 선택·이동·저장/복원
- [x] 실제 앱·모델·적대 검증 및 PR

CI 실행 및 머지 상태는 [PR #4772](https://github.com/ohah/maru/pull/4772)의 checks와 merge 기록을 따른다.

### 검증 기록

`test-agent-hub` 44개, `test-agent-hub-native` 31개, viewport/상태표시줄 39개,
CLI 49개, MCP 64개가 통과했다. 실제 AppKit/PTY와 결정적 provider로 서로 다른 pane의 동시 실행,
같은 pane의 대기, 완료 보고 뒤 native 종료 전 잠금, 독립 허브 설정 및 두 실행의 앱 재시작 복구를 확인했다.
이는 실제 모델 응답 검증이나 최종 CI 완료를 뜻하지 않는다.

bash/zsh/sh/dash/ksh/csh/tcsh/fish/nu/pwsh 모두 실제 parser 및 controlling PTY에서 빈 인자·개행·
인용부호·한글 전달, gate 게시 전 대기, 부모 종료 시 exit 75, provider 종료 뒤 기존 셸에서 실제 명령
실행을 검사했다. 실패 cohort와 성공 cohort는 저장소 밖 evidence 경로에 각각 보존한다.

### 2026-12-05 가독성·겹침 추가 요청

사용자가 하단 상태바/터미널 겹침과 컨트롤 영역의 정보 밀도를 지적하고 웹 레퍼런스 기반 개선을 요청했다.
[Linear UI refresh](https://linear.app/changelog/2026-03-12-ui-refresh)와
[Warp Agent Management](https://docs.warp.dev/platform/managing-cloud-agents/)의 공개 화면만 비교했다.
구현 코드는 참고하거나 복사하지 않는다. 제목/상태/보조 정보의 위계, 절제된 선택 표시, 일관된 여백을
Maru의 기존 semantic token 및 published UiNode로 독립 구현한다. 전용 chat UI/ACP는 추가하지 않는다.

큰 runtime grid가 남은 제품 경로를 controlled smoke로 만들어 상태바 영역의 terminal 셀에
clip index가 없음을 재현했다. 활성/비활성 terminal pane과 상태바 항목이 자기 viewport를 함께
발행하도록 바꾼 뒤 동일 검사가 통과했다. 이는 사용자의 자연 발생 빈도 측정이 아니며 실제 AppKit
resize/PTY 행 수 및 before/after PNG는 별도 검증한다.

### 최종 후보의 앱 검증

서로 다른 pane 병렬/동일 pane 직렬, 완료 보고와 실제 종료 분리, 병렬 수 축소,
첫 worker 선종료, 허브별 설정/ID 유지와 정상 Quit 재시작을 변형한 actual AppKit/PTY
통합 5회를 통과했다. 모델 선택·작업 재시도/취소/보관·provider 선택은 published UiNode 좌표를
통한 실제 app.click으로 확인했다. 기존 persistence 및 move/stop/stop-idle/stop-sibling/
worker-exit-idle 회귀도 통과했다. 첫 worker 선종료 때 전체가 stopped로 보이던 오류는
실제 실패 artifact를 보존하고 모든 worker의 상태 및 live surface를 합산하도록 수정했다.

실제 커널 PTY 크기와 capture의 행 수/마지막 행 마커를 네 차례 resize에서 대조하고
제품 Metal PNG에서 상태표시줄과 출력의 경계를 확인했다. 최종 CI와 실제 모델 호출 결과는
PR에 별도로 기록하며, 위 결정적 provider 결과를 모델 호출 결과로 계산하지 않는다.

실제 Claude 컨트롤러→Codex 총괄 및 Codex 컨트롤러→Claude 총괄 양방향에서 MCP 메시지
요청/응답을 교환한 뒤 지정 pane만 조작하고 파일·capture·hub 완료를 대조했다.
결정적 provider 결과와 독립된 모델 API 실행이다. CI/머지 상태는 PR에서 확인한다.

전체 AppSession CI에서 RB2-8의 이전 shell 문자열 prefix 비교가 실패했다. 새 argv data transport와
맞지 않는 구현 표현 검사를, 기록된 session ID/권한 모드/model/cwd 및 실제 SpawnRequest 환경 전달
검사로 바꿨다. RB2-8을 좁은 native gate에도 포함해 해당 재개 경로가 기본 허브 검증에서 빠지지
않도록 한다. 이 변경은 product 실행 코드를 바꾸지 않으며 실패 로그는 별도 보존한다.
