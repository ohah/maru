# MCP 세션 메타데이터와 호출 수명

`maru mcp`는 브라우저 도구에 더해 기존 CLI의 읽기 전용 세션 메타데이터를 제공한다.
터미널 출력 읽기·입력·종료·inspection을 새로 공개하지 않는다.

## 조회 계약

- `sessions_list {window?}`는 `maru sessions list [--window …]`와 같은 파서·요청·출력을 쓴다.
- `session_get {id}`는 `maru session get <id>`와 같다. ID는 JSON의 정확한 정수 범위
  0..9007199254740991이며 정수 값인 `7.0`도 받는다. 문서의 숫자를 문자열로 우회하지 않는다.
- MCP와 CLI 모두 `control_client.runSessionMetadata`를 호출하고, 기존 `auth.self`의 pane
  selector와 서버의 metadata scope 판정을 유지한다. 창 필터는 조회를 좁힐 뿐 권한을 넓히지 않는다.
- MCP 인자로 `inspect`, `anonymize`, scope나 capability를 받지 않는다. 호출별로 새로 인증한다.
  서버의 unauthorized/malformed/종료 오류는 MCP `isError:true`로 전달한다.

## 실행·취소 계약

MCP 2025-06-18의 [취소](https://modelcontextprotocol.io/specification/2025-06-18/basic/utilities/cancellation)와
[ping](https://modelcontextprotocol.io/specification/2025-06-18/basic/utilities/ping)을 따른다.

입력 스레드는 `ping`, 초기화, 도구 목록과 취소를 계속 처리한다. 도구 실행은 worker 하나에서
직렬화한다. 대기는 8개, 대기열에 복사한 요청 줄과 문자열 ID의 합은 8MiB까지다. 넘으면 해당 도구 호출만
오류 결과를 받는다. 진행·대기 중 같은 ID의 중복 호출도 거절한다. 숫자 `7`과 문자열 `"7"`은 다르다.
응답은 줄 전체를 잠금 안에서 쓰므로 서로 섞이지 않으며, 빠른 응답이 앞선 도구 응답보다 먼저 올 수 있다.

`notifications/cancelled {requestId}`는 일치하는 진행/대기 호출만 취소한다. 요청 형식의 취소,
잘못된 인자·알 수 없는 ID·이미 끝난 ID는 실행을 취소하지 않는다. 취소가 완료보다 먼저 판정되면
그 원래 호출의 응답을 보내지 않는다. 완료 응답을 보낸 뒤 도착한 취소는 무시한다.

대기 호출은 실행 전에 제거한다. 진행 호출은 소유한 컨트롤 소켓을 `shutdown`해 응답 대기를
깨운다. FD를 빌려 닫지 않는다. worker의 등록 해제와 실제 close는 같은 잠금을 사용해 재사용된
FD에 취소가 닿지 않게 한다. 연결 전후에 취소 상태를 확인해 연결 전에 도착한 취소도 놓치지 않는다. 결과 파일은 게시 전에도 취소를 확인한다. 다음 호출은 새 취소 상태를 갖는다. 일반 CLI에는 이 상태가 없다.

취소는 이미 앱·페이지에 전달된 조작의 rollback을 뜻하지 않는다. 네이티브 파일 시스템 호출처럼
OS가 반환하지 않는 작업을 강제 thread-cancel하지 않는다. 그런 작업이 돌아올 때까지 worker와
다음 도구 호출은 기다릴 수 있지만 입력 스레드는 ping·취소를 계속 받는다. 도구 내부 처리 실패는 같은 요청 ID의 JSON-RPC internal_error로 답해 무응답으로 남기지 않는다. 입력 EOF는 기존
일괄 스크립트와 같이 받은 호출을 마친다. 출력 실패·입력 오류는 남은 작업을 철회한다. worker 출력 실패는 별도 CLOEXEC wake pipe로 입력 대기를 깨워, stdin이 열린 채라도 종료한다. 내부 pipe는 항상 FD 3 이상으로 옮겨 닫힌 stdin을 덮지 않는다.

## 검증

`zig build test-mcp-session-metadata`는 조회 5묶음과 수명 5묶음·출력 게시 취소·내부 처리 실패·wake pipe 소유권의 독립적인 공격 가설을 검사한다.
등록 20개 중 7개는 import 선언 재고 검사이므로 새 기능의 행동 조건 수에 합산하지 않는다.
숫자/형/주입·scope 상승·균일 오류·복구, 형이 다른 취소 ID·FD 소유권·큐 취소·상한·중복·EOF를 포함한다.

같은 타깃의 Python process gate는 실제 제품 MCP 러너를 별도 프로세스로 띄운다.
조회 6건은 실제 Unix 소켓의 auth/request 바이트·프레임 분할·오류·연결 종료·복구를,
수명 8건은 고의로 답하지 않는 peer 앞에서 ping/목록 응답·취소·다음 호출과 exec/screenshot
스트림 대기 취소·큐 상한과 실행 전 취소·reader/worker 양쪽 stdout 폐쇄 때의 정리와 닫힌 stdin 보존을 본다. 5초 응답 상한은 기능적 hang 판정이며 성능 수치가 아니다.
peer가 앱의 권한을 흉내내므로 이 결과를 실제 앱의 auth 정책·GUI 검증이라고 주장하지 않는다.
기존 control-socket/인가 검사와 전체 관련 회귀를 별도로 확인한다. Windows는 기존 transport 미지원이다.
