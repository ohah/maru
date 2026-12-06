# 초단명 PTY 출력 보존과 에이전트 안정성

## 범위

2026-12-06 사용자 승인: 빠르게 종료하는 프로세스의 출력 유실을 수정하고, 여러 허브/창의
취소·정상 Quit 복원·이동을 섞어 안정성을 검증한다. ACP/앱 전용 채팅 UI는 추가하지 않는다.

## 재현과 원인

증거 루트: `/Users/yoonhb/Documents/maru-validation/pty-short-exit-20261206`.
독립 C 실험은 같은 출력과 exec를 유지한 채 부모의 slave close 시점만 바꾼다.
자식 종료 후 부모가 마지막 slave를 닫는 조건은 0바이트, 부모가 먼저 닫거나 읽을 때까지 유지하면
18바이트다. closed stdio 0/5에서도 각각5회 동일하다. 부모가 끝점을 더 오래 보관하는 방식은
EOF를 막으므로 제품 수정으로 택하지 않는다.

자식이 `/dev/tty`를 열고 닫으면 제어 터미널의 session reference가 유지되어 종료 때 drain 경로를
거친다. exec 전 open/close도 같은 효과가 있음을 별도 실험에서 확인했다. XNU의 cttyopen,
exit의 ttywait/revoke 소유권을 근거로 하며 해당 구현 코드를 복사하지 않는다.

## 구현·검증 계획

- [x] Maru PTY의 지연 parent + handshake 없는 실제 target으로 수정 전 실패를 보존한다.
- [x] child setup에서 제어 tty reference를 확보하고 FD를 닫는다. 실패는 기존 terminal stage/errno로 전달한다.
- [x] 20개 이상 구분된 조건: stdio/FD_CLOEXEC 조합, 출력 크기·backpressure, 실제 종료 코드,
  raw read/reader 경로, pending output 중 close, FD 반환·reap·초기화 실패를 검사한다.
- [ ] Debug/Fast 집중 검사와 5회 반복, 실제 앱/CLI/MCP, 여러 허브/창의 취소·복원·이동을 검사한다.
- [ ] 전체 경계·필수/활성 CI 확인 후 PR과 merge 결과를 검증하고 작업 worktree를 정리한다.

기존 FD oracle의 ACK는 유지한다. 그 oracle의 측정 수명과 실제 초단명 target의 drain 보장은
별도 검사이며, 무작정 sleep하거나 ACK를 제품 target에 강제하지 않는다. close는 기존 bounded
종료와 reader join 계약을 유지한다. 실제 강제 kill 전에 쓰지 않은 데이터까지 보장하지 않는다.

## 집중 검사 재고

`test-pty-stdio`는 Debug/Fast 각53개 검사다. 기존49개를 유지하고 신규4개 안에서
구분된 실행 조건34개를 검사한다: ACK 없는 closed stdio 8조합과 CLOEXEC 7조합,
0/1/4095/4096/4097/65536/1048576 byte × raw/readEvent 14조합, 정상 종료42/126/127 3조합,
이미 출력한 채 막힌 target의 close 1개, 제어 tty open의 실제 EMFILE·terminal stage·reap/FD 회수 1개다.
매회 실제 exec target을 쓰며 5회 단순 반복은 이 조건 재고에 추가하지 않는다.

원래 kernel 제어군은 `kernel-last-slave-close-results.json`, exec 전 reference 대조는
`kernel-preexec-tty-reference-results.json`이다. `maru-before.log`의 양 모드 실패와 원시
test/source는 `before-capsule`에 보존했다. 첫 큰-output close fixture는 4096바이트 write의 완료를
기다려 자신도 backpressure에 막혔다. 64바이트 성공 write 후 sidecar readiness를 게시하도록
수정했으며 `TargetDidNotWrite` 기록을 제품 실패로 세지 않는다. 첫 번들의 웹 의존성 누락도
별도 하네스 준비 오류로 보존했다.

zsh interactive timeout은 수정 전 메인에서도 재현했다. 시스템 시작 파일이 background job을
생성해 첫 exit를 거절했다. partial wire output과 baseline/candidate를 보존하고 전역 profile을
변경하지 않았다. 정상 제품 입력·출력 통합15개는 `/bin/sh`의 Debug/Fast로 별도 판정한다.

초기 혼합 검증은 복원된 ended slot의 정보 안내를 닫지 않아 새 task가 대기했다. `mixed-notice-03/restore-overlay.png`에서 실제 메시지를 확인했다. scheduler의 overlay 보호를 바꾸지 않고 fixture의 명시적 `--ack-restore-info`로 notice 상태/영속 상태를 검사하고 Escape로 닫는다. destructive confirmation은 승인하지 않는다. 후속 검증은 이 UI 경로를 포함한다.

## 반복 복원의 target provenance 보정

`mixed-long-01`은 14개 완료 cycle 뒤 세 번째 복원에서 retry task60의 `session_send_text`가
`NotTerminal`로 실패했다. `hub_task`는 종료된 슬롯의 숫자 ID44를 target으로 돌려주었다.
`control_agent_hub_scope.refresh`가 첫 rebind 때 resource epoch를 현재 값으로 바꾸지만,
이후 refresh에서 selector_epoch의 과거 출처를 무시하고 원래 숫자 ID를 다시 해석한 것이 원인이다.

원래 selector epoch가 현재 GUI가 아니면 refresh를 반복해도 runtime anchor 경로만 사용한다.
새 native 회귀는 첫 rebind 후 두 번째/세 번째 refresh에서 잘못된 숫자 ID의 다른 실제 pane을
허용하지 않는지 검사한다. `scope-before.log`는 수정 전 실패이며 원시 binary/source는
`scope-before-capsule`에 보존했다. managed 권한이나 scope 경계를 완화하지 않는다.

## 종료 후 스크롤백 거절과 공유 연결

`capture-diag-app`의 실제 즉시 종료 C target에서 첫 history capture는 성공했지만 runtime 종료 후
다음 요청은 host가 `invalid_request`로 거절했다. `applyCaptureResponse`가 이 정상 error envelope를
`ProtocolError`로 반환하여 response settlement가 공유 Client를 poison했다. 진단 source와 번들을
`capture-before-remote-runtime.zig`/`capture-before.app`에 보존했으며 제품 로그 instrumentation은 제거했다.

알려진 1-field error envelope를 request rejection으로 먼저 settle하고 그 뒤 `CaptureUnavailable`
등의 작업 오류로 반환한다. 알 수 없는 코드·추가/중복 필드·잘못된 타입은 계속 protocol failure다.
종료 뒤 host history를 새로 보관하는 정책이나 viewport로의 조용한 fallback은 추가하지 않는다.
실제 앱 검증은 즉시 종료 C target의 stdout/stderr를 viewport에서 확인하고, history 거절 뒤에도
별도의 살아 있는 observer의 history capture와 target close가 가능한지 검사한다.

`fast-app-after-01`은 두 번째 leader exit 뒤 `TargetClosed`였다. 정상 종료된 Term을 자동으로
제거하는 기존 제품 정책이므로, 임의 시점에 사라진 pane의 viewport를 계속 조회하는 검사를
성공 조건으로 삼지 않는다. 앱 출력 검사는 살아 있는 terminal owner 안에서 실제 C subprocess가
즉시 종료한 뒤 stdout/stderr를 확인한다. 별도 leader-exit 검사는 history 거절(`CaptureUnavailable`)
또는 GUI 제거(`TargetClosed`) 뒤 observer의 host history 조회가 되는지 확인한다. PTY leader가
즉시 종료해도 원시 바이트가 보존되는 보증은 PTS22/PTS23의 실제 exec 검사로 분리한다.
