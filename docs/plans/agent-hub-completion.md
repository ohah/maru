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
Claude는 사용자 재로그인 뒤 실제 호출을 확인했다. 당시 CLI의 도구 목록 85개와 Claude의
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

- [x] raw PTY 출력의 bounded offset 조회를 현재 output lease와 CLI/MCP 공통 계약에 연결한다.
  cursor의 수명·gap·host exec 전후 구분을 명시하고, 기존 live subscription과 producer 비차단을 유지한다.
- [x] 일반 Claude/Codex 간 self/list/send/receive/reply/status/wait를 실제 foreground 신원에 연결한다.
  사용자 제공 runtime/주소는 credential로 쓰지 않는다. Hub 역할의 현재 변경 권한도 우회하지 않는다.
- [x] 메일박스가 비어 있지 않다는 이유만으로 upgrade를 막는 원래 임시 guard를 가져오지 않는다.
  실제 필요한 request/reply receipt를 handoff의 호환 가능한 section으로 보존하고 실행 후 대조한다.
- [x] 실제 앱/두 provider 왕복, CLI/MCP 동등성과 20개 적대적 조건을 최종 통합 tree에서 재검증한다.
- PR·필수 CI·머지 상태는 [#4769](https://github.com/ohah/maru/pull/4769)의 GitHub 상태가 권위다. 로컬 통과와 머지를 같은 뜻으로 쓰지 않는다.

저장·UI 후보에 대해 순수/native 검사와 정상 Quit/취소/두 창 복원/작업 관리 UI를 다섯 번 반복했다.
실제 모델의 성공은 별도 한 작업씩의 검증이다. Claude는 controller가 위임 prompt에 포함한
태그를 처음 명령으로 전달해 실패한 뒤, 캡처를 확인하고 올바른 명령으로 수정해 성공했다.
첫 시도를 깨끗한 성공으로 세지 않으며 최종 파일과 pane 캡처를 독립 대조했다.


### CLI/MCP 통합 후보 검증 기록

일반 mailbox는 앱 소유 PTY와 영속 host에 같은 순수 정책을 연결했다. self/list는 실제
Codex·Claude 각각에서 확인했고, Claude controller→Codex supervisor의 send/receive/reply/wait
왕복 및 후속 bash 명령도 실제 provider가 수행했다. 초기 왕복 실행은 최종 검증을 통과하지
못했다. 마지막 controller 응답 전에 harness가 종료한 경우, 모델이 sender 전용 wait를 recipient에서
호출한 경우, 주소에 provider를 추가해 strict parser가 거부한 경우를 서로 구분해 보존했다.
이 결과를 모든 도구 호출이 오류 없이 성공한 것으로 기록하지 않는다. 주소 schema는
runtime_id·incarnation만 받는 중첩 객체로 명시했다.

영속 경로에서는 worker가 종료되는 순간 화면 배치의 일부만 socket에 쓴 상태에서 purge가
PartialFrame으로 공용 연결을 닫았다. 이미 쓴 배치의 끝까지 drain한 뒤 해당 tracker만 은퇴하도록
고쳤다. 동일 회귀의 이전 동작은 ended-retirement-red.log에서 실제 실패하고, 후보는 형제/control
FIFO·tracker generation·메모리 정산을 보존한다. read_error도 surface를 exited로 표시하므로
이를 provider 종료로 쓰지 않는다. 초기 remote metadata의 PID가 0인 경우도 있어 dispatcher가
검증한 foreground job의 PID·kernel 시작 시각을 별도로 저장하고 종료/교체를 판정한다.

session_read_output은 256 KiB raw ring과 epoch를 사용한다. 실제 영속 AppKit/PTY fixture
raw-history-host-native-02에서 첫 observer 전 출력, 5-byte offset 이어 읽기, NUL/ANSI/0xff,
CLI/MCP 일치와 잘못된 epoch/epoch 없는 resume 거부를 확인했다. 이 fixture는 짧은 /tmp 경로에서
실행하고 정상 종료 후 regular evidence를 Documents로 복사했다. 첫 긴 경로 실행은 Unix endpoint
길이 제한으로 실패한 harness 환경 사례이며 제품 통과로 계산하지 않는다.

순수 mailbox 10개, handoff codec 1개, kernel/PTY proof 및 spawn 계약 29개, 공통 automation 47개,
MCP 계약 64개를 실행했다. provider 종료 proof도 receipt와 함께 handoff codec에서 보존하고,
답변 뒤 recipient가 끝나도 TTL까지 답을 읽는다. kernel 조회 실패를 죽음으로 간주하지 않는다.

첫 통합 후보에서 남았던 gate는 실제 host exec 전후 receipt 대조, 최종 후보 실제 provider/두 PTY 경로 재검증,
통합 적대적 검증 5회 및 전체 boundary·CI다. 앞선 저장/UI 후보의 5회 결과를 이 추가 변경의
최종 검증으로 대체하지 않는다. mailbox-boundaries-01.log는 scanner의 server 소스 512 KiB
읽기 한도와 새 capability를 켜지 않은 전체 feature fixture에서 실패했으며 아직 전체 통과가 아니다.


추가 마감 검증에서 로컬 agent wait의 무응답 socket read가 지정 1초를 넘겨 2.5초에도
끝나지 않는 반례를 재현했다. 로컬 connect/write/read/poll과 host connect/status polling이
하나의 마감을 공유하도록 수정했다. 합성 Unix peer 7조건(즉시 답, pending 뒤 답, 무응답,
pending 뒤 무응답, trickle, 반복 알림, 계속 pending)을 검사하고, native fd를 닫아 같은 번호에
다른 socket을 붙이는 반례도 실행했다. 원본 fd를 빌리면 새 socket이 shutdown되고, 별도
CLOEXEC duplicate를 등록하면 새 소유자가 유지된다. 이는 GUI 인증 증거와 구분한다.

실제 Claude controller와 Codex supervisor의 양쪽 PTY 경로는 오류 없는 도구 호출, 메시지 ACK,
명령 파일·pane 대조, native worker 종료와 보관까지 완료했다. 증거는
mailbox-real-mixed-host-05 및 mailbox-real-mixed-local-02다. 이들은 마감 보강 이전 후보이며,
최종 보강 뒤 실행을 별도로 남긴다. 첫 통합 5회는 25개 substep이 통과했고, 마감 보강을
포함한 두 번째 최종 5회는 별도로 기록한다.

개발용 서로 다른 generation 바이너리의 실제 same-PID exec에서 RuntimeManager의 PTY 두 개,
pending/answered receipt, exec 뒤 reply와 동일 요청 retry, core 화면 및 후속 입력, 새 raw epoch를
대조했다. test-agent-mailbox-exec는 Apple release authorizer를 우회하는 제품 기능이 아니라
별도의 개발 fixture다. 이 머신의 유효 코드 서명 identity가 0개라 기존 signed-release gate는
실행하지 않았고, 제품의 Apple signer 검증도 약화하지 않았다.


### 최종 로컬 후보 (마감·fd 소유권 보강 포함)

mailbox-final-adversarial-v2/results.json의 25개 substep이 모두 exit 0이다. 아래 20개
독립 조건을 포함한 계약 검사와 실제 exec, Quit/취소/두 창 복원, 작업 UI, 실제 앱 소유/영속
PTY의 CLI·MCP 경로를 다섯 번 반복했다. 이전 후보의 다섯 번으로 최종 보강을 대신하지 않았다.

| 독립 조건 | 실행과 판정 |
|---|---|
| 요청 본문으로 caller를 주장 | 순수 parser가 추가 identity를 거부 |
| 다른 recipient/incarnation으로 수신·응답 | 잘못된 birth와 recipient 거부 |
| 같은 request ID·같은 payload 재전송 | 한 receipt 유지 |
| 같은 request ID의 다른 payload/expiry | conflict 거부 |
| 다른 sender/request에 답하거나 답을 바꾸기 | 상관관계·동일 reply 바이트만 허용 |
| 64/128-bit 주소의 JSON 왕복 | 최대 정수도 fixed-width hex로 손실 없이 유지 |
| sender/runtime 종료 | 해당 incarnation/전체 runtime의 요청 제거 |
| 답변 뒤 recipient 종료 | 이미 받은 답은 TTL까지 유지 |
| handoff 중 모든 allocation OOM | 누수·기존 상태 유실 없이 실패 |
| 손상 handoff·알 수 없는 required section | 기존 receipt 보존·호환 불가 거부 |
| receipt/PID proof의 각 field 변경 | 최종 capture digest 불일치 감지 |
| 실제 generation 1→2 exec | 같은 host/PTY PID·receipt·후속 reply/retry 유지 |
| kernel 조회 불가·PID 재사용·pane 부재 | 모름은 유지, 확인된 종료/교체만 writer 해제 |
| observer 전 출력·NUL/ANSI/0xff·ring wrap | raw byte 보존·gap과 offset 명시 |
| producer/read lock 경합 | producer 비차단·빠진 구간은 gap |
| reader 교체·미래 offset | 새 epoch·잘못된 cursor 거부 |
| 일부 화면 배치 전송 중 runtime 종료 | 배치 끝까지 drain, 형제/control FIFO와 정산 유지 |
| 무응답/조각/알림 반복/pending polling | 지정 마감을 넘겨 기다리지 않음 |
| native Client 원본 fd 종료·재사용 | negative control은 새 socket 손상, duplicate 등록은 보존 |
| 실제 UI·Quit·두 창·재시도/취소/보관 | 설정·큐·같은 PID 유지, 후속 writer 직렬 수행 |

최종 실제 provider 실행 mailbox-final-real-host-01과 mailbox-final-real-local-01도
모델 tool trace·별도 파일·pane 출력·native exit를 대조해 통과했다. 실제 provider 호출은
합성 fixture의 다섯 번과 구별하고, 이 통제된 작업의 결과를 모델의 일반 성공률로 해석하지 않는다.

전체 check-boundaries는 mailbox-boundaries-03.log, exit 0이다. 초기 두 실행의 실패는
같은 디렉터리에 보존했다. 초기 통합판의 focused 검사는 Hub 32개, native Hub 17개, mailbox 10개와
handoff 1개, kernel/PTY·spawn 29개, automation 48개, MCP 64개다. 별도 native automation
14개와 workspace header 32개·boundary 2개도 통과했다. 실제 release signer 경계는 위에 적은
인증서 제약으로 미검증이며, 원래 hub 창 종료 뒤 이동한 role의 소유권 이전과 OS 재부팅·전원 차단은
이 fixture가 검증한 경계가 아니다.

### CI 후속 검증

Windows cross-target가 Unix 전용 WaitDeadline을 의미 분석하던 경로를 기존 transport
gate로 차단하고, cancellation의 fd sentinel을 없앴다. prepared-reader 회귀 fixture는
출력 기록을 소유하는 큐의 I/O를 초기화하며, PTY를 읽기 전에 history가 존재하고
abort/join 뒤 회수됨을 automation focused gate(49개)에 포함한다. 헤더 hover 골든은
통합 사이드바의 검색 줄 이동에 해당하는 아래 6px만 갱신했다. 아이콘·판 영역은
이전 10장과 픽셀 동등하고 접힘·도크 4장은 바뀌지 않았다.

CI의 UI provider fixture는 임의 y 스캔 중 Model/Tasks를 눌러 검사 화면을 바꾸는
반례가 로컬에서도 재현됐다. 고정된 960×600 fixture의 provider 버튼 중심만 눌러
같은 AppKit 입력과 상태 확인을 유지한다. C4 Quit 실패 fixture는 HOME을 상대 경로로
주던 것을 success fixture와 같은 절대 경로로 맞춘다. 제품 저장소는 기존처럼
상대 HOME을 거부하며, immutable checkpoint·취소·원본 inode 보존 판정은 유지한다.

macOS shard 0에서 기존 real-lsp-retry focused gate가 fake LSP 설치에 의존하지 않아
차가운 checkout에서 RLC1이 실패하는 배선 누락도 확인했다. completion gate는 이미 설치를
의존했지만 별도 retry gate에는 없었다. 실패 gate의 로컬 cold 반례를 보존하고 해당 run에 설치 의존성을
직접 연결하고, 기존 실행 파일을 보존해 치운 상태에서 focused gate를 실행한다.

후속 수정본의 `ci-repair-adversarial/results.json`은 5회 × 5단계가 모두 exit 0이다.
`ci-repair-cross-targets-02.log`의 cross-target, automation 49개·MCP 64개,
`ci-repair-rlc-cold-red.log`/`green.log`의 설치 누락 재현·6개 통과, C4 실제 Quit
성공/취소, 양쪽 provider UI launch, 재촬영한 header hover 14장의 골든 2개가 통과했다.

후속 실제 Claude→Codex 영속 host 교환은 통과했다. 로컬 추가 표본 하나에서는
controller가 빈 mailbox를 약 25번 본 뒤 먼저 정상 종료했고, supervisor의 뒤이은
send는 수락됐으나 wait가 `recipient_exited`를 돌려 pane 작업을 하지 않았다.
해당 실패 자료를 보존한다. bounded print fixture의 대기를 횟수 대신 agent_self.now의
180초 창으로 명시해 SDK/MCP 시작 전 정상 대기와 모델의 조기 포기를 구분한다.
이는 대화형 CLI 전체의 무실패 보장이 아니며 이전 성공으로 실패 표본을 덮지 않는다.

`ci-repair-real-local-deadline/verified-result.json`에서 명시된 대기 창의 실제
Claude→Codex local 교환·지정 pane 작업이 succeeded/settled로 통과했다.
`ci-repair-boundaries-final.log`는 전체 경계 검사 exit 0이다.

### 전체 AppSession suite의 기존 fixture 정합

최초 후속 CI의 전체 AppSession 7,566개 중 3개가 실패했다. LW1은 자동화 Quit의
보호 대상 포커스 호출을 허용 목록에 반영하지 않아 6 대 7로 어긋났다. 새 허용
자리의 protected 우선 선택과 quit request 뒤 포커스 순서를 추가로 검증한다.
두 no-scroll 그룹 드래그 fixture는 agent 영역이 차지하는 높이를 빼고도 고정
600px 창의 마지막 카드 좌표를 클릭했다. 실제 viewport 안의 카드만 누르도록
1200px fixture와 명시적 bottom 사전 조건을 사용한다. 제품은 화면 밖 클릭을
받도록 바꾸지 않았고 기존 재-arm/고스트/commit 판정을 유지한다.

`full-suite-sidebar-red.log`에서 LW1과 SG4 실패를 로컬 재현했고, 재-arm 실패의
CI 원본도 보존했다. 세 회귀를 `test-agent-hub-native`에 추가해 20개가
`full-suite-sidebar-green.log`에서 모두 통과했다. 앞선 7,566개 전체 결과는
세 실패를 포함한 결과로 유지하며 최종 HEAD의 새 CI 결과와 구분한다.

재실행의 `full-suite-repair-adversarial/round-1-ui`는 제품 동작 판정은 통과했지만
생성 직후의 PPM을 sips가 읽어 exit 13이 됐다. fixture의 exists()는 최종 픽셀
쓰기 완료가 아니었다. `ppm-readiness/result.json`에서 P6 magic/헤더/부분 body의
변환 실패(13)와 완성 body 성공(0)을 통제 재현했다. 이제 정해진 P6 헤더와
width×height×3 전체 바이트 크기가 맞은 뒤에만 변환하며 단순 지연을 추가하지 않는다.

최종 후속 fixture 판의 `full-suite-repair-adversarial-v2/results.json`은
5회 × 5단계 모두 exit 0이고, native focused 20개와 전체
`full-suite-repair-boundaries.log`도 exit 0이다. 제품 bytes는 이 fixture-only
후속에서 바뀌지 않았으며 실제 모델 호출의 앞선 성공·조기 종료 표본을 함께 보존한다.


### 창 소유권·중지 수명 보강 (2026-12-05)

실제 앱에서 역할 workspace를 다른 창으로 옮긴 뒤 원래 창을 닫으면 provider PID는 살아 있지만
원래 창의 허브가 닫혀 `NotCurrentAgent`가 발생했다. 물리 이동과 별개였던 허브 owner가 원인이다.
이동 전에 독립 허브 충돌을 검사하고, 물리 이동 뒤 같은 객체의 소유권을 넘긴다. 전체 창 이동은
설정·보관 이력만 남은 허브도 넘긴다. 사용한 목적지 허브를 덮어쓰거나 큐를 병합하지 않는다.

또한 중지에 쓰던 `active_term`은 Term이 하나인 pane에서는 닫지 않는 명령이었다.
기존 `agent_term` 경로로 정확한 역할 Term을 닫아 마지막 Term/pane/workspace cascade와 확인을 유지한다.
첫 MCP 호출이 없는 provider는 별도 문제가 있었다. 원격 Term을 로컬 backend에서 조회했고,
올바른 backend를 써도 root 소유 `/usr/bin/login`의 시작 시각이 EPERM으로 비어 있었다.
해당 PTY 뿌리의 단일 사용자 직속 자식에 대해 부모·uid·세션·시작 시각을 확인해 exec chain을 추적한다.
종료 신원은 checkpoint에 보존하며, 모호하거나 누락된 신원은 실행 슬롯을 해제하지 않는다.

검증 도구는 `test-agent-hub-native`와 `tools/test-agent-hub-lifecycle-app.py`다.
로컬 후보에서 집중 native 26개와 전체 `check-boundaries`가 통과했다. 실제 AppKit/PTY/CLI/MCP의
이동·중지·첫 RPC 전 중지·형제 Term 보존·첫 RPC 전 SIGTERM을 5회씩, 총 25회 실행해 통과했다.
서로 다른 적대적 조건 24개를 `adversarial-review.json`에 기대값·실제 결과·근거로 기록했다.
정상 Quit 취소/승인 후 재실행, 게시된 workspace checkpoint 이후 GUI SIGKILL과 동일 PID 복원도 통과했다.
실제 Claude/Claude와 Codex/Codex는 각각 MCP로 독립 터미널 명령 실행·캡처·파일 대조·완료와 종료까지 통과했다.
이는 제한된 단일 작업이며 대화형 TUI나 모델의 일반 성공률을 검증한 것은 아니다.

실제 모델 하니스의 관찰자를 명령 대상과 분리했다. 같은 터미널에서 foreground 명령이 돌면
관찰용 자식 CLI의 OS 출처가 거부될 수 있었다. 대상 셸은 첫 prompt 준비를 확인하고,
관찰 조회만 명시적 `AdminBusy` 응답을 20초 내 재시도한다. 변경 명령과 인증 실패는 재전송하지 않는다.
최종 모델 tool trace는 성공 결과를 엄격히 검사하며 이전 실패도 보존한다.

CI는 수명주기 시나리오 5개를 기존 macOS 앱 wiring 단계에서 순차 실행한다.
로컬 증거와 이전 후보 실패 자료는 `/Users/yoonhb/Documents/maru-validation/agent-hub-ownership-20261205`에 보존한다.
로컬 통과와 최종 CI·머지 상태는 별개다.
