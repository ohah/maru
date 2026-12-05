# CLI와 MCP의 Maru 전체 제어

사용자 요청(2026-12-03): pane·터미널·Maru 앱 조작을 CLI와 MCP 양쪽에 제공한다.
세션 metadata 조회만으로 완료했다고 하지 않는다. OS의 다른 앱을 조작하는 기능은 이 범위가 아니다.

## 공통 계약

- CLI가 파싱·명령 실행을 소유하고 MCP는 같은 명령의 얇은 어댑터다.
- 기존 Unix socket, peer identity, main-thread marshal, opaque surface ID를 재사용한다.
- 존재하지 않는 서버 메서드를 help나 MCP 목록에 먼저 공개하지 않는다.
- 성공 응답은 실제 적용/큐 수락/사용자 확인 대기를 구별한다. 실패를 `ok`로 숨기지 않는다.
- 모든 요청은 대상 ID를 고정한다. 포커스가 바뀌어도 다른 터미널에 입력하지 않는다.
- 입력은 기존 local/remote input owner를, 출력은 backend의 스냅샷을 사용한다.
- 메인 스레드에서 PTY의 blocking read/write를 하지 않는다.
- MCP의 취소·큐 상한·ping 응답성과 CLI의 정확한 종료 상태를 유지한다.

## 제공할 표면

| 범위 | CLI와 MCP 공통 기능 |
|---|---|
| 터미널 | 목록·상세, 화면/scrollback 읽기, raw text·키 전송, 생성·포커스·닫기·크기 조정, 출력 구독 |
| pane/워크스페이스 | 트리 조회, 가로/세로 분할, 포커스·닫기·크기 조정, 이동·워크스페이스 생성/선택/이름 변경 |
| 창 | 목록·생성·선택·닫기, 크기/위치, 최소화·전체 화면 |
| 앱 | 명령 카탈로그·현재 상태, 기존 메뉴/팔레트 액션 실행, 파일 열기, UI 키·문자·포인터 입력 |
| 설정 | schema/현재 값 조회, 검증된 값 설정·기본값 복원, 기존 저장/전파 경로 재사용 |
| 이벤트 | 생명주기/선택/출력 구독과 연결 종료 시 소유 구독 정리 |

기존 브라우저 도구와 세션 metadata 도구는 유지한다. 문서에만 있는 Phase 2/3 메서드를
서버·실제 앱·CLI·MCP·help까지 함께 연결하고, UI에만 있던 액션은 기존 디스패처에 위임한다.

## 권한 결정

2026-12-04 사용자 결정: 서버가 Maru pane에서 온 출처를 확인한 에이전트 요청은 별도 승인 없이
전체 제어를 허용한다. AI 계정/모델을 인증한다는 뜻이 아니다. 기존 `resolveSelfOrigin`이 OS의
peer PID·foreground 작업/조상 사슬에서 찾은 pane만 근거로 쓰고, 클라이언트가 보낸 selector는
권한의 근거로 쓰지 않는다. 권한은 요청마다 재검사하며, pane이 사라지거나 출처를 증명하지 못하면
존재 확인/인자 검사 전에 균일 unauthorized로 거절한다. 다른 uid·웹 콘텐츠의 native bridge는 넓히지 않는다.

## 구현과 검증 순서

1. 범용 명령 DTO/파서·CLI/MCP 대응표와 오류·대상 고정 계약.
2. 기존 capture·key encoder·input owner의 실제 terminal read/write 배선.
3. pane·워크스페이스·앱 액션. split/spawn 실패, 마지막 pane 닫기, 실행 중 작업·미저장 편집기의 확인 유지.
4. Swift가 소유한 OS 창 동작·설정 저장/모든 창 전파·UI 입력.
5. 이벤트/출력 구독과 취소·FD·종료 정리.
6. 각각 실제 프로세스/PTY와 Native 앱 경로, CLI/MCP 동등 결과, 서로 다른 적대 조건 20개 이상,
   최종 HEAD 필수 CI를 확인한다. parser/mock/Metal Lab을 실제 OS 입력 증거로 바꿔 말하지 않는다.

현재 작업 트리에는 공통 명령 정의를 재사용하는 CLI 진입점·MCP 등록·서버·Native/AppKit
실행 경로를 연결했다. 공통 focused 46개, MCP 계약 64개, Native focused 14개,
메타데이터/취소 focused 21개가 통과했다(각각 선언 인벤토리 포함; 합산 고유 테스트 수 아님).
stdio 프로세스 14조건과 합성 peer 캡처 전송 28조건도 통과했다.

실제 격리 AppKit 앱의 foreground PTY에서 local·persistent-host 두 모드로 CLI/MCP를
실행했다. 화면 캡처, 512KiB 초과 스크롤백 청크 전송, raw text·키, pane 분할·이동·포커스,
창 이동·크기·최소화, 워크스페이스 생성·이름 변경·창 간 이동, 에디터 입력·실제 파일 저장,
설정 저장·재읽기·기본값 복원, 외부 프로세스의 selector 위조 거부를 확인했다.

검증 중 수정한 원인은 요청 marshal에 main wake가 없었던 것, 메뉴 재구성 시 기존 submenu를
다른 부모에 재부착했던 것, 저수준 파일 attach만 호출해 새 문서 caret을 만들지 않았던 것이다.
원격 캡처는 선택 복사 API를 재사용하지 않는다. `runtime_capture_v1` 협상과 typed request로
host-owned 불변 history를 pin/read/release한다. per-connection 4개·각 8MiB 상한,
64KiB raw 청크를 쓰고 연결/attachment 종료 때 해제한다. application 쪽 대용량 전달도
기존 capture atomic 상태머신·outbound watermark·writer를 사용한다.

이벤트/출력 구독과 창 전체 화면 진입·복귀, 클릭·스크롤, 실행 중 작업·미저장 문서 닫기 보호도
실제 앱에서 확인했다. 구독 중 ping·취소 후 다음 요청과 승인 후 실제 foreground 권한 상실도
확인했다. 연결 구현과 로컬 앱 동작 행렬은 완료했으며 최종 gate와 PR/CI를 확인 중이다. 현재 기록은 최종 HEAD/머지 증거가 아니다.
실제 실행 자료는 `~/Documents/maru-validation/cli-mcp-app-control-20261204/`에 모으며,
실행 중 Unix socket은 복사하지 않고 요청/응답·로그·결과·실패 스택만 보존한다.

### 구독 연결 계약(2026-12-04)

- `session subscribe-output <id> --duration-ms <1..30000> --max-bytes <1..8388608>`와
  MCP `session_subscribe_output`은 같은 live subscription을 유한 배치로 수집한다.
  기본 1초·1MiB이며 과거 출력 재생은 capture/scrollback을 쓴다. wire는 ack →
  base64 raw 청크 → terminal marker이고 CLI/MCP는 전체 검증 후 base64 결과를 반환한다.
  ANSI·NUL·비 UTF-8 바이트를 보존한다. 취소/권한 상실/누락/느린 구독자는 부분 성공이 아니다.
- PTY reader는 시작 전에 256KiB 고정 ring을 준비하고 producer가 기록한다. 구독자 읽기와 경합하면 기다리지 않고
  gap을 기록한다. 구독자가 생산자를 막지 않으며, gap은 명시적 subscriber_lagged 오류다.
  local lease는 reader 종료 뒤에도 참조 수로 살아 있고 host-backed 구독은 별도 read-only
  observer 연결을 가진다. GUI ClientSlot/Term/AppSession 포인터를 worker로 넘기지 않는다.
- `events subscribe --duration-ms <1..30000> --max-events <1..256>`와 MCP
  `events_subscribe`는 시작 이후 관측한 created/closed/selection/changed·cwdChanged·navigated를
  유한 배치로 반환한다. wire는 ack 이후 변경 즉시 notification을 push하며 events.complete로 끝난다. 같은 sessions.list DTO를 쓰고 명령 경계 및 25ms snapshot 관측을 사용한다.
  영속 감사 로그·이전 cursor replay·모든 중간 UI 전이의 무손실 기록은 제공하지 않는다.
  8구독·각 metadata/event 512KiB 상한, caller 재검사, disconnect/서버 종료 시 정리를 둔다.
- MCP는 기존 단일 명령 worker를 유지한다. 구독 배치 중 다른 tools/call은 큐에서 기다리며
  ping/취소는 계속 처리한다. 별도 CLI/클라이언트에서 앱을 조작하며 구독할 수 있다.

위 연결은 아직 최종 전체 검증/PR/CI/머지 완료 기록이 아니다.

검증 중 추가 수정: AppKit 전체 화면 애니메이션 중 반대 토글을 버리지 않고 마지막 요청을
완료 delegate 다음 main turn에 적용한다. 로컬 viewport 캡처는 live-bottom `snapshot()`만
읽던 문제를 고쳤다. history와 screen의 현재 viewport 범위를 read-only로 합성하며 선택,
view offset, dirty 상태를 보존한다. 이 회귀는 수정 전 실패/수정 후 통과를 남겼다.

최종 로컬 동작 행렬은 일반 모드(native38)·영속 host 모드(native39)에서 통과했다.
좌/중/우 클릭과 범위 밖 포인터, 모든 scope의 닫기 보호, 문자열·색상·enum·수치 설정,
주입/범위 오류의 파일 불변, 실제 cwd 변경 이벤트, 즉시 notification 전달,
8개 구독/9번째 busy 및 disconnect 후 재구독을 포함한다. 합성 전송은 capture 28·output 24·
events 29의 서로 다른 조건이며 OS 인증 증거와 구별한다. UI 디자인 변경·물리 HID 검증은 아니다.

추가 회귀 검증에서 취소 후 준비된 출력 청크가 들어가거나 성공 종료를 보내는 경쟁을 재현했다.
취소·출력 큐 삽입·종료 판정을 같은 잠금 경계에 두고 새 OS 권한 검사를 수행한다.
실제 outbound channel을 사용한 실패/통과 자료와 집중 회귀 2개를 남겼다.
다른 창의 설정 편집 중 전역 설정 저장이 진행되던 문제도 실제 앱에서 재현했다(native37).
설정 쓰기 전 모든 창의 overlay·미저장 설정을 확인하며 두 모드 모두 파일 불변을 검증했다.

전체 macOS 앱 검사에서 구독이 비었는데도 pump가 시계·할당자에 접근해 기존 부분 초기화
테스트가 실패했다. 빈 구독은 I/O 접근 전에 반환하며 이 회귀와 기존 drain 경로 3개를
집중 gate에 포함했다. 전역 설정 저장이 추가한 세 번째 재로드 경로도 기존 메뉴 검사에 반영했다.

`test-automation-host-contracts`는 중립 host 계약 전체 26개를 기본 test·macOS-only에 연결한다.
기존 태그 번호는 유지하고 추가된 capture를 16번·전체 17개로 고정하며, 두 곳의 raw 무효값
검사는 마지막 유효 태그 이후부터 검사한다. 정상 6개 capture 동작과 잘못된 크기·ID·offset을
함께 검사한다. 기존 16개 기대값의 실패와 수정 후 전체 계약 통과 자료를 보존한다.
