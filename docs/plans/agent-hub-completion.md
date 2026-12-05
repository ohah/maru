# 에이전트 허브 확장과 실제 모델 검증

요청 범위는 provider 선택 기억, 세부 모델, 작업 큐와 이력 영속화, 작업 관리 화면,
창별 독립 운영, 기존 영속 터미널 복원과 실제 AI 수행이다. 아래 항목이 남은 동안 전체 완료로 표시하지 않는다.

## 실제 실행 경로

기존 외부 CLI → PTY → invocation-local Maru MCP 경로를 유지한다. ACP 이관은 이 작업에 포함하지 않는다.
컨트롤러는 작업을 제출하고, supervisor는 현재 lease 안에서만 변경한다. 결과 보고 이후에도 실제
프로세스가 종료되어야 다음 작업을 실행한다. 실제 공급자 테스트는 유료 호출이므로 opt-in으로 분리한다.

`tools/test-agent-hub-real-ai.py`는 별도 HOME, 소켓, 작업 디렉터리와 실제 AppKit 앱을 사용한다.
Codex 컨트롤러의 대화 입력은 테스트에서만 단일 exec 요청으로 공급한다. supervisor는 제품이 구성한
CLI 인자를 그대로 사용한다. 모델의 MCP 호출 기록, 앱 상태, 터미널 캡처, 생성 파일을 함께 대조한다.
이는 물리 키보드 입력이나 대화형 Codex TUI의 승인 화면 검증은 아니다.

2026-12-05 첫 실행에서 실제 모델 응답은 성공했으나 MCP 호출은 Codex 승인에서 차단되었다.
제품 launcher는 사용자 요청인 자동 허용을 **maru_hub 서버에만** invocation-local로 설정한다.
다른 MCP 서버나 셸 sandbox 정책을 변경하지 않는다. Maru 내부의 출처·incarnation·lease 검증은 계속 적용한다.
설정 근거는 [Codex MCP 구성](https://developers.openai.com/codex/mcp/)의
`default_tools_approval_mode`다. 실제 재실행 결과가 나오기 전에는 수정 검증 완료로 세지 않는다.
Claude는 사용자 재로그인 뒤 실제 호출을 확인했다. 최신 CLI의 도구 목록 85개와 Claude의
허브 도구 8개 노출도 확인했다. 사용자 첨부 화면의 browser-only 목록은 이 환경에서 재현되지
않았으므로 실행 바이너리·연결 설정 차이를 확정 원인으로 단정하지 않는다. Claude launcher는
`--strict-mcp-config`와 서버 범위 `--allowedTools`를 사용한다.

실제 Codex/Codex와 Claude/Claude 실행은 작업 제출, MCP 입력, 별도 bash의 명령 실행,
캡처, 독립 파일 대조, 완료와 native 종료까지 성공했다. Claude 첫 수행은 역슬래시가 포함된
테스트 명령을 다르게 전달해 실패했고 모델도 실패로 보고했다. 해당 증거는 보존하고 최종
테스트 명령을 escape가 필요 없는 `echo … | tee …`로 명확히 했다. 이 성공은 한 작업의
통제된 재현이며 모든 AI 작업의 성공률이나 대화형 TUI 검증을 뜻하지 않는다.

## 왼쪽 통합 배치

사용자 요청에 따라 Agents/Workspaces 전환 탭을 제거한다. 검색창 아래 에이전트 영역과
그 아래 기존 workspace 목록을 함께 둔다. 짧은 창에서 에이전트 영역은 독립 스크롤하고
워크스페이스 표시 공간을 남긴다. 검색 필드의 IME/hit 영역은 에이전트 예약 높이를 포함하지 않는다.
컨트롤러의 실제 대화는 기존 CLI 터미널에서 유지하고 왼쪽 영역에서 열 수 있다.

## 구현된 저장 계약

- 창별 hub 식별자는 workspace v1에 additive 필드로 저장한다. 기존 v1 파일을 계속 읽는다.
- provider별 model 선택과 단조 증가 ID, 큐, 결과를 창별 파일에 원자적으로 저장한다.
- 작업 은퇴는 큐 공간을 반환하고 이력은 보존한다. 재시도는 별도 작업 ID를 발급한다.
- 저장된 surface 번호만으로 권한을 복구하지 않는다. 영속 host/runtime의 실제 재연결을 확인한다.
- 실행 중이던 작업은 확인 없이 재실행하지 않는다. 미확정 실행은 화면에 표시하고 중복 writer를 막는다.
- 여러 창은 각각 큐와 설정을 갖는다. 이동한 터미널 때문에 다른 창의 lease가 섞이지 않아야 한다.
- 작업 화면은 공용 UiNode의 paint/hit geometry를 사용하고 터미널 입력을 가로채지 않도록 경계를 명시한다.

## 완료 판정

순수 codec/model·native 어댑터·실제 앱을 구분해 기록한다. 재시작, 창 두 개, 취소 후 재시도,
저장 실패와 손상, 기존 터미널 재접속을 검증한다. 최종 변경에 대해 독립적인 적대적 조건 20개와
필수 CI를 통과해야 한다. 합성 provider의 성공으로 실제 Claude/Codex 수행을 대체하지 않는다.

## 검증 기록과 남은 경계

2026-12-05 후보 빌드에서 다음을 실행했다. 머지 상태는 이 기록과 별개다.

- `test-agent-hub`: 32개. 모델/시작 인자, 역할·writer, 재시도 OOM, codec OOM과 손상 입력, 공용 UiNode의 paint/hit/clip/가상화.
- `test-agent-hub-native`: 17개. 실제 private 디렉터리 잠금·원자 게시·symlink 거부, 손상 상태 보존과 복구 파일 재읽기,
  프로세스 시작 시각 기반 종료 판정, 네이티브 권한과 이력 읽기.
- 실제 AppKit/PTY/CLI/MCP fixture: Quit 취소 후 계속 실행, 정상 Quit 후 같은 host/runtime 재접속,
  두 창의 독립 hub/model, 실행 중·대기 중 큐 유지, 원래 provider PID 유지와 추가 중복 launch 없음,
  후속 FIFO 수행 및 은퇴 후 상세 이력 조회를 확인했다.
- 실제 UI 클릭: 모델 선택, 실패 작업 재시도, 중복 재시도 비활성, queued 취소, 보관 후 상세 조회.
  왼쪽 에이전트/작업 화면 아래 기존 workspace 목록이 계속 보이는 Metal PNG를 남겼다.

재현해 수정한 두 실패는 다음과 같다. 없는 pane을 곧바로 프로세스 종료로 간주하면 아직 살아 있는
writer의 자리를 풀었다. 이제 저장된 PID와 kernel 시작 시각으로 같은 프로세스의 종료를 확인한다.
또한 JSON escape 후 archive 크기가 raw 문자열 기준 읽기 상한보다 커지면 정상 이력을 읽지 못했다.
읽기 상한을 bounded model의 최악 인코딩 길이에서 유도했다. 두 경우 모두 실패한 테스트 로그를 보존했다.

자동화에서 Cmd-Q를 NSMenu로 dispatch하는 동안 `NSApp.terminate`가 중첩 루프로 들어가,
같은 요청의 다음 Enter를 처리하지 못한 원인도 실제 stack sample로 확인했다. 자동화 메뉴 Quit는
기존 in-app 확인·최종 checkpoint 경로를 요청하고 반환한다. 물리 메뉴 Quit의 경로는 유지한다.

다음 한계를 완료 증거와 혼동하지 않는다.

- 합성 provider fixture는 유료 모델의 판단을 검증하지 않는다. 실제 Claude/Codex 수행은 별도 opt-in 실행이다.
- 저장은 원자적 파일 교체와 fsync 경계다. APFS 전원 차단·장치 flush를 보장하는 검증은 아니다.
- surface 번호는 앱 인스턴스 안의 handle이다. 재시작 후 도구로 live pane을 다시 조회해야 하며,
  저장 파일의 host/runtime identity만으로 역할을 다시 연결한다. 임의 prompt 속 숫자를 자동 치환하지 않는다.
- 확인되지 않은 살아 있는 프로세스는 재실행하지 않고 복구 대기 상태를 유지한다. 손상 파일도 빈 큐로 덮어쓰지 않는다.
- 다른 살아 있는 창에 같은 workspace를 적용하면 설정만 새 hub에 복제한다. 실행 중 큐를 복제하지 않는다.
- OS 재부팅, 전원 차단, 원래 hub 창을 닫은 뒤 다른 창으로 옮겨 둔 role의 소유권 이전은 이 restart fixture가 검증한 경계가 아니다.

20개 적대적 조건은 아래 독립 가설로 구분한다. 같은 검사를 반복한 횟수로 채우지 않는다.

| 조건 | 판정 |
|---|---|
| 1. 잘못된 model 토큰/인자 주입 | 모델 선택을 거부하고 기존 값 유지 |
| 2. provider 전환 후 별도 model 유실 | provider별 선택 유지, live 변경 거부 |
| 3. 저장 task ID counter 역행 | decode 거부 |
| 4. 저장 incarnation counter 역행 | decode 거부 |
| 5. slot/binding incarnation 불일치 | decode 거부 |
| 6. stopped slot의 live binding | decode 거부 |
| 7. running task의 active 누락 | decode 거부 |
| 8. supervisor 대신 controller가 writer owner | decode 거부 |
| 9. 자기 자신/0으로 향하는 retry 이력 | decode 거부 |
| 10. 아직 발급하지 않은 origin incarnation | decode 거부 |
| 11. queued task에 writer owner 주입 | decode 거부 |
| 12. 같은 origin의 idempotency key 중복 | decode 거부 |
| 13. codec/retry 도중 매 allocation OOM | 누수·부분 소유권 게시 없이 실패 |
| 14. 취소·완료 뒤 늦은 mutation | 기존 lease가 변경하지 못함 |
| 15. 완료 보고 뒤 살아 있는 provider | 다음 writer 시작/은퇴 거부 |
| 16. pane만 사라지고 프로세스는 생존 | writer 유지, 다른 kernel 시작 시각이면 종료로 판정 |
| 17. 최악 JSON escape 길이의 prompt/result | archive 후 바이트 그대로 재조회 |
| 18. 두 저장 owner/symlink/손상 파일 | 잠금·읽기 거부, 손상 바이트 보존, 수리 후 재읽기 |
| 19. 실제 UI 중복 재시도·취소·보관 | 새 retry 하나, cancelled 전이와 보관 후 상세 유지 |
| 20. 실제 Quit 취소/재시작과 창 두 개 | 설정·큐·원래 PID 유지, 후속 순차 수행 |

## 같은 요청의 CLI/MCP 잔여 작업

초기 Draft #4769(`feat/control-plane-cli-mcp`, 원래 HEAD
`3cd968680d9e2ae1e9f3a325ef64f5eac02e4b3f`)의 독립 변경을 현재 main과 대조했다.
알림 수정은 이미 같은 patch가 들어갔고, editor URL도 현재 코드에 재배치되어 있다.
현재 자동화 registry/도구 목록/자동 허용을 예전 구현으로 덮어쓰지 않는다.
아래 항목이 끝나기 전에는 #4769 또는 전체 요청을 완료·머지로 표시하지 않는다.

- [ ] raw PTY 출력의 bounded offset 조회를 현재 output lease와 CLI/MCP 공통 계약에 연결한다.
  cursor의 수명·gap·host exec 전후 구분을 명시하고, 기존 live subscription과 producer 비차단을 유지한다.
- [ ] 일반 Claude/Codex 간 self/list/send/receive/reply/status/wait를 실제 foreground 신원에 연결한다.
  사용자 제공 runtime/주소는 credential로 쓰지 않는다. Hub 역할의 현재 변경 권한도 우회하지 않는다.
- [ ] 메일박스가 비어 있지 않다는 이유만으로 upgrade를 막는 원래 임시 guard를 가져오지 않는다.
  실제 필요한 request/reply receipt를 handoff의 호환 가능한 section으로 보존하고 실행 후 대조한다.
- [ ] 실제 앱/두 provider 왕복, CLI/MCP 동등성과 20개 적대적 조건을 최종 통합 tree에서 재검증한다.
- [ ] 기존 Draft #4769의 최종 범위와 증거를 갱신하고 필수 CI 후 머지 상태를 확인한다.

저장·UI 후보에 대해 순수/native 검사와 정상 Quit/취소/두 창 복원/작업 관리 UI를 다섯 번 반복했다.
실제 모델의 성공은 별도 한 작업씩의 검증이다. Claude는 controller가 위임 prompt에 포함한
태그를 처음 명령으로 전달해 실패한 뒤, 캡처를 확인하고 올바른 명령으로 수정해 성공했다.
첫 시도를 깨끗한 성공으로 세지 않으며 최종 파일과 pane 캡처를 독립 대조했다.
