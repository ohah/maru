# 개발 명령

`mise exec -- zig build test-agent-mailbox test-agent-wait-transport test-session-host-ended-retirement test-session-host-ended-tracker-diagnostics test-automation-control test-automation-mcp-contracts -j2`는
일반 에이전트 요청/응답·handoff codec·kernel provider proof·부분 전송 종료와 CLI/MCP schema를 검사한다.
실제 provider 왕복은 `tools/test-agent-hub-real-ai.py --exchange --provider claude --supervisor-provider codex --persistent ...`로 별도 실행한다.
`--persistent`를 빼면 앱 소유 PTY다. `tools/test-automation-native-app.py`는 raw read-output의 이전
출력·offset·epoch·MCP 동등성도 검사한다. Unix socket 길이 때문에 짧은 `/tmp` 실행 경로를 쓴다.

`mise exec -- zig build test-agent-hub test-agent-hub-native test-agent-view-state -j2`는 검색창 아래 에이전트 영역의
역할·작업 수명·provider argv·published geometry와 native 위임·입력 경계를 검증한다.
`python3 tools/test-agent-hub-native-app.py --app <검증 앱> --cli <같은 빌드의 maru>
--output <새 증거 디렉터리> --provider codex`는 격리 HOME·실제 AppKit/PTY·CLI/MCP에 가짜
외부 CLI를 연결한다. `--provider claude`도 같은 계약을 검증하며 실제 모델 API 호출과 구별한다.
`--launch ui`는 역할별 provider 를 `hub provider` 로 고르고, 시작한 총괄이 [작업 목록](task-list.md)의 줄로 보여
그 줄을 실제 AppKit 클릭으로 열 수 있는지 검증한다.
`--supervisor-provider`로 혼합 provider를 검사하고 `--launch default --provider claude`는
provider를 생략한 CLI 시작의 Claude 기본값을 검사한다. 제품 Metal PPM을 PNG로 변환해 보존한다. [허브 계약](agent-control-hub.md)을 따른다.

`--screen models`는 `hub model` 로 고른 모델이 다음 실행의 provider 인자에 실리는지, `--screen tasks`는
작업 재시도(기다리는 재시도는 겹쳐 만들지 않는다)·취소·보관을 `hub` CLI 로 검사한다.
`python3 tools/test-agent-hub-persistence-app.py --app <앱 실행 파일> --cli <maru> --output <새 디렉터리>`는
별도 HOME/host에서 정상 Quit·취소·재실행과 두 창의 설정·큐·동일 provider PID 복원을 검사한다.
`python3 tools/test-agent-hub-real-ai.py --provider claude --app <앱 실행 파일> --cli <maru> --output <새 디렉터리>`는
실제 모델 호출을 사용하는 opt-in 검사다(`codex`도 가능). 기존 로그인은 읽기만 사용하며 모델 사용량이 발생한다.

워커 완료부터 실제 표시까지의 마지막 입력 귀속은
[단계 진단 명령과 검증 범위](../tools/editor-input-stream/parse-stage-results.md)를 따른다.
`parse_stage_study.py`는 진단 전용 앱의 50ms 단일/공유 뷰를 수집하고,
`parse_stage_report.py`는 보관 앱·소스·도구·원시 기록을 대조해 다시 계산한다.
`parse_stage_review.py`는 실제 자료의 독립 손상 거절과 원본 보존을 검사한다.

추가 `prepare.py --display-stages`의 프레임·제출·표시 진단과
`display_stage_review.py`의 실제 프레임 손상 대조는
[설치 이후 표시 계약](../tools/editor-input-stream/display-stage-results.md)을 따른다.

`--frame-wake-control` 진단 앱의 예약 대조·입력/유휴 CPU·tick/draw와 손상 검증은
[실행과 결과](../tools/editor-input-stream/frame-wake-results.md)를 따른다.
`frame_wake_study.py`·`frame_wake_report.py`·`frame_wake_review.py`가 각각 수집·재계산·독립 손상을 맡는다.

추가 `--target-frame-control`의 대상 창 예약·투영 예산과 `target_frame_review.py`의 손상 대조는
[대상 예약 실행/판정](../tools/editor-input-stream/target-frame-results.md)을 따른다.

`frame_tail_report.py`의 전체 첫 표시 귀속과 추가 `--observer-cpu` 앱의 thread CPU 분리·
`observer_cpu_review.py`의 실제 손상 대조는 [상위 지연 재현 계약](../tools/editor-input-stream/frame-tail-results.md)을 따른다.

`prepare.py --deferred-retry-control`의 동일 대상 예산 후보 간 재시도 대조는
`deferred_retry_study.py`·`deferred_retry_report.py`·`deferred_retry_review.py`가 수집·재계산·손상 검증을
맡는다. [재시도 실험](../tools/editor-input-stream/deferred-retry-results.md)을 따른다.

`prepare.py --observer-posts-control`의 완료 JSON 재읽기/재사용과 재시도 교차 비교는
`observer_posts_study.py`·`observer_posts_report.py`·`observer_posts_review.py`가 담당한다.
[관측 비용 분리](../tools/editor-input-stream/observer-posts-results.md)에 신원·CPU 정산과 명령을 적는다.

`prepare.py --observer-work-control`은 handler 검사별 CPU/wall을 기록한다.
`observer_work_study.py`·`observer_work_report.py`·`observer_work_review.py`의 같은 앱 켬/끔 비교와
첫 입력 연결은 [작업별 귀속](../tools/editor-input-stream/observer-work-results.md)을 따른다.

색 표시의 단계 분해와 timer 30/60/120Hz 대조는
[실행·판정 계약](../tools/editor-input-latency/stage-results.md)을 따른다.
`stages.py`는 기존 원시 시각을 다시 검증하고, `cadence.py`는 격리 설정으로 실제 입력을 비교한다.
`review_stages.py`는 실제 자료의 의미 변조 거절과 원본 보존을 재현한다.

`mise exec -- zig build test-editor-bracket-continuation -j2`와 `-Doptimize=ReleaseFast`는
전체 프레임 게시 뒤 괄호 분석의 작업 지속과 완료 뒤 idle을 검증한다. 14개 제품 행동과
4개 모듈 초기화를 강제하며 비동기·공유·IME preedit·편집/Undo·옵션 전환·빈/미지원 문서를 대조한다.
[입력 지연 계획](plans/editor-input-latency.md)에 재현과 실제 표시 재측정의 범위를 기록한다.

`mise exec -- zig build test-editor-completion-resolve-stop -j2`와 `-Doptimize=ReleaseFast`는
상세 요청의 미리 읽기/Enter 대기 중 실제 primary/auxiliary/다른 root 종료, 재시작,
끄기·켜기와 늦은 결과를 검사한다. 9개(행동 5개, 초기화 4개)를 강제한다.
[상세 요청 종료 계획](plans/lsp-completion-resolve-stop.md)의 실제 프로세스/직접 응답 구분을 따른다.

`mise exec -- zig build test-editor-feature-stop -j2`와 `-Doptimize=ReleaseFast`는
semantic·inlay·symbols·fold·highlight의 auxiliary/primary 종료, 재시작, disable/enable와
다른 root 종료를 검사한다. 12개(행동 8개, 초기화 4개)를 강제한다.
[문서별 종료 출처 계획](plans/lsp-feature-stop-origin.md)에 직접 응답 전달과 실제 PID 종료의 범위를 적는다.

`mise exec -- zig build test-editor-completion-stop -j2`와 `-Doptimize=ReleaseFast`는
실제 auxiliary/primary 종료·재시작, LSP 비활성화와 다른 root 종료의 자동완성 대기를 검사한다.
7개(행동 3개와 모듈 초기화 4개)를 강제하며 직접 주입과 프로세스 종료의 구분은
[종료 출처 계획](plans/lsp-completion-stop-origin.md)을 따른다.

`mise exec -- zig build test-editor-signature-restart -j2`는 서버 종료·재시작과 LSP 재활성화 뒤
시그니처 대기 복구를 검사한다. 다른 primary/auxiliary와 호버 소유권은
[서버 종료 복구 계획](plans/lsp-signature-restart.md)의 대조를 따른다.
같은 gate의 SIGE1/2는 빈 결과 뒤 합쳐진 후속 요청과 취소·가시성·응답 출처를 검사한다.
현재 16개(제품 행동 12개와 모듈 초기화 4개)이며 ReleaseFast도 실행한다.
[빈 응답 계획](plans/lsp-signature-empty-followup.md)에 증거 범위를 적는다.

`mise exec -- zig build test-editor-read-origins -j2`는 시그니처·참조 계열의 주 서버 충돌,
실제 Surface 전환과 Save As 뒤 응답/재시도 및 기존 정상 헬퍼를 검사한다.
[응답 소유 계획](plans/lsp-signature-reference-origins.md)에 직접 주입과 실제 서버 증거의 경계를 적는다.

`mise exec -- zig build test-editor-hover-origins -j2`는 두 주 서버의 hover seq 충돌,
실제 Save As 뒤 늦은 내용·timeout, 기존 포인터/진단/시그니처·보조 서버 대조를 검사한다.
실행 경계와 미검증 범위는 [호버 출처 계획](plans/lsp-hover-response-origin.md)을 따른다.

저장·정의 응답의 출처와 수명은 `mise exec -- zig build test-editor-save-pipeline test-editor-definition-origins -j2`로 검증한다.
실제 fake subprocess의 두 root 요청 충돌, Save As 선행 저장과 닫힌 원본의 알림을 검사하며,
직접 응답 주입·기존 방어의 소스 감사·미검증 경계는 [감사 계획](plans/lsp-save-and-response-audit.md)을 따른다.

### 총괄 대화와 창 이동 검증

`zig build macos-app-build`로 앱을 빌드한 뒤 아래 명령을 각각 실행한다. 출력 경로는 매번 새 디렉터리로 정한다.

- `python3 tools/test-tab-transfer-app.py --output /tmp/maru-tab-run`은 격리한 앱에서 탭을 새 창으로 분리하고, 탭과 사이드바의 워크스페이스를 각각 원래 창에 놓는다. 실제 AppKit 창과 PTY를 쓰고 드래그 정보는 시험에서 만든다.
- `zig build macos-tab-drag-smoke`는 창 안의 재정렬과 취소를 확인한다.
- SSH 작업은 `MARU_TEST_SSH_TASK_FIXTURE="$tmp/args.json" zig build test-agent-hub-native`로 일회용 시험 인자를 만든 뒤
  `python3 tools/ssh/task_e2e.py "$tmp/args.json"`로 확인한다. `tmp`는 방금 만든 개인 임시 디렉터리를 쓴다. 실제 SSH 서버와 모의 CLI를 쓴다.
- `python3 tools/test-task-chief-live.py --lead codex --worker claude --output /tmp/maru-lead-run`은 **실제 계정과 모델 사용량**을 쓰는 선택 시험이다.
  각 역할에 `claude` 또는 `codex`를 지정한다. 격리한 앱에서 총괄을 열고 비대화형 CLI로 프로젝트 생성, 예약 등록·조회·취소, 작업 실행과 목표 전달을 확인한다.
  결과 로그에 대화와 로컬 경로가 있으므로 공개하지 않는다. 대화형 CLI의 승인 화면이나 키 입력은 이 시험이 확인하지 않는다.

### 원격 pane 대표 선택

`mise exec -- zig build test-remote-pane-selection-contract test-remote-pane-selection -j2`와
`-Doptimize=ReleaseFast`는 같은 밀리초의 연속 클릭, 클릭 시계 역행, 이후 이벤트의 대표 승계,
surface 격리·퇴역·없는 pane, 가득 찬 테이블의 선택과 퇴출을 검사한다. 제품 검사는 사이드바의
실제 마우스 경로와 최근 세션·대표 슬롯의 일치를 확인한다. 실제 tmux/SSH나 물리 GUI 검증은 포함하지 않는다.
- [원자적 자동완성 확정](editor-completion-commit.md): `mise exec -- zig build test-editor-completion-contract test-editor-completion test-editor-completion-overlays -j2`.


최신 편집 비용의 재측정은 [현재 메인 귀속 계획](plans/editor-current-frame-attribution.md)을 따른다.
`python3 tools/editor-frame-measure/test_summary.py`와 `python3 tools/editor-storage-measure/test_summary.py`는
구간 버전·혼합 기록·호출 누락·시간 포함과 기존 저장소 판정을 검사한다.
`python3 tools/editor-provider-measure/summarize.py <자료 경로> --frame-details`는 두 workload의
전체 근거와 정확성 대조를 검증한 뒤 첫 입력·전체 분포 및 프레임/저장소 표를 추가한다.

## Native 파싱·변경 범위 비용 진단

`python3 -m unittest discover -s tools/editor-native-parse-measure -p 'test_*.py'`로
원시 계수·제품 대응·JSON 버전 타입의 순수 판정자를 검사한다.
이 순수 판정자는 기존 `check` CI에서도 실행한다. SDK와 실측 원시 자료는 필요하지 않다.
`baseline.py`는 기존 Provider의 성능/정확성 40프로세스를, `run.py`는 별도 바이너리의
콜백 진단 10프로세스를 실행한다. `verify.py`는 Git 원본·실제 소스·보관 바이너리·로그를 대조하고,
`adversarial.py`는 실제 자료의 격리 사본에서 다섯 독립 가설과 정상 전후 대조를 수행한다.
`positive.py`는 초기·구조 변경·취소/재개를 별도 실제 C 실행으로 확인한다. 만료 강제는 그 대조 사본에만 적용한다.
각 명령의 고정 원문·의존성·새 외부 경로 인자는 [도구 명령](../tools/editor-native-parse-measure/README.md),
의미와 한계는 [계획](plans/editor-native-parse-attribution.md)을 따른다. 제품 코드·실제 UI 지연의 변경은 아니다.

- 접힘 범위 승격 내부 비용: [사본 준비·실행·집계·독립 손상 검증](../tools/editor-fold-promotion-measure/results.md). 후보 조회·범위 변환·설치와 그 안의 보이는 줄·마무리를 구분한다.
- pane 구문 내부 비용: [사본 준비·실행·집계·독립 손상 검증](../tools/editor-pane-syntax-measure/results.md). 본문과 미니맵·고정 머리줄의 호출 범위를 구분한다.
- pane 색/그리기 목록 비용: `python3 tools/editor-lowering-measure/run.py --output <새-외부-경로> --deps "$PWD/zig-pkg" --modes 1 --workloads typing,shared`. 별도 `--resume --run-only --prefix verify --verify-each-edit 1 --repetitions 1` 실행과 [계획/검증 범위](plans/editor-pane-lowering-attribution.md)를 따른다.

- 캐시 아래 원격 커밋 검증: `mise exec -- zig build test-editor-scm-cache-root -j2`. 실제 메시지 파일 경로 유출과 정상 캐시 저장소를 구분하며, [판정 범위](plans/editor-scm-cache-path-test.md)를 따른다.
- 고정 머리줄 변경 범위 재사용: `mise exec -- zig build test-editor-sticky-changes test-editor-sticky-symbols test-editor-fold-changes test-editor-fold-cache -j2`. [검증 범위](plans/editor-sticky-change-reuse.md)를 따른다.
- 공유 분할 고정 머리줄 요약: `mise exec -- zig build test-editor-sticky-snapshot test-editor-sticky-snapshot-product -j2`. [독립 참조·거절 조건과 검증 범위](plans/editor-shared-sticky-summary.md)를 따른다. 제품 검사는 macOS 전용이다.
- 워커 심볼 요약 준비: `mise exec -- zig build test-editor-sticky-preparation test-editor-parse-worker test-editor-parse-view -j2`와 `-Doptimize=ReleaseFast`. [취소·OOM·실제 뷰 조회와 대조 계획](plans/editor-async-sticky-preparation.md)을 따른다.
- 워커 접힘 후보 준비: `mise exec -- zig build test-editor-fold-preparation test-editor-parse-worker test-editor-parse-view -j2`와 `-Doptimize=ReleaseFast`. [byte 후보·뷰 복사·실패 복구](plans/editor-async-fold-preparation.md)를 따른다.
- 워커 괄호 전체/증분 잎 준비: `mise exec -- zig build test-editor-bracket-preparation test-editor-parse-worker test-editor-parse-view test-editor-bracket-continuation -j2`와 `-Doptimize=ReleaseFast`. [현재 판·취소·색/탐색 경계](plans/editor-async-bracket-preparation.md)를 따른다.
- 워커 단계별 진단: `tools/editor-parse-incremental/brackets.py --stages`와 독립 `stage_report.py`의 인자·모집단은 [도구 README](../tools/editor-parse-incremental/README.md)를 따른다. 제품 계측이나 GUI 표시 측정이 아니다.
- 워커 접힘 후보 증분 비교: `tools/editor-parse-incremental/brackets.py --folds`의 인자는 [README](../tools/editor-parse-incremental/README.md)를 따른다. 괄호 재사용은 유지하며 접힘 후보 재사용만 대조한다.
- 공유 분할 괄호 목록: `mise exec -- zig build test-editor-bracket-snapshot test-editor-bracket-snapshot-product test-editor-bracket-reposition -j2`. [완료 목록·할당 실패·원본 종료·색과 탐색 대조](plans/editor-shared-bracket-snapshot.md)를 따른다. 제품 검사는 macOS 전용이다.
- `mise exec -- zig build test-editor-shared-bracket-edit test-editor-shared-bracket-edit-product -j2`: 공유 편집 후 완료한 괄호 목록의 독립 재사용·실패 복귀·색/탐색과 실제 분할 입력·Undo/Redo를 검증한다.
- `mise exec -- zig build test-editor-bracket-range-cursor test-editor-bracket-range-cursor-product -j2`: 범위 수집의 독립 전체 순회·오류 복구·cursor 불일치·할당 실패와 제품 색/탐색·Undo/Redo를 검사한다. `-Doptimize=ReleaseFast`도 지원한다. [계획과 재현](plans/editor-bracket-range-cursor.md)을 따른다.
- pane 프레임 준비 비용: [사본 실행·집계·독립 손상 검증 명령](../tools/editor-pane-measure/results.md). 제품을 바꾸지 않으며 pane 내부 호출만 센다.
- `mise exec -- zig build test-editor-snapshot-clone -j2`: 원본 버퍼·최초 Snapshot 종료 뒤 복사 Snapshot의 독립 참조를 검사한다. 증분 인계 실측·결함 대조는 [별도 명령](../tools/editor-parse-incremental/README.md)을 따른다.
- 파싱 완료 통지: [hook·재무장·퇴역 통지 검증](../tools/editor-parse-notify/README.md). 실제 main queue·문서 수명 연결은 다음 runtime 검증을 따른다.
- native 파싱 서비스: `mise exec -- zig build test-editor-parse-worker test-editor-parse-worker-native test-syntax -j2`(macOS). 실제 큐·취소·자원 반환과 production-mode 실행을 [검증](../tools/editor-parse-worker/README.md)한다. UI에는 연결하지 않았다.
- 파싱 요청 수락 문턱: `mise exec -- zig build test-editor-parse-request -j2`. `begin`·준비 후 `publish`·현재 결과의 단발 `accept`·닫기/고갈 무효화를 검사한다. [실제 Zig 결함 대조](../tools/editor-parse-request/README.md)를 따른다.
- 파싱 결과 인계 기계: `mise exec -- zig build test-editor-syntax-stamp test-editor-shared-parse-core test-editor-shared-parse-product -j2`. [검증 범위와 제품 연결 조건](plans/editor-shared-parse-reuse.md)을 따른다.
- 변경 범위의 복사 계보: `mise exec -- zig build test-editor-change-origin test-editor-change-origin-product -j2`. [계보 발급·재사용 조건과 남은 실측](plans/editor-shared-change-origin.md)을 따른다. 제품 검사는 macOS 전용이다.
- 공유 분할 계보 전달: `mise exec -- zig build test-editor-shared-origin-snapshot test-editor-shared-snapshot -j2`. [적용 전제·실패 경로와 분할 준비/첫 입력 실측](plans/editor-shared-origin-snapshot.md)을 따른다. macOS 전용이다.
- 구문 편집 비용 귀속: [사본 실행·집계·독립 결함 검증 명령](plans/editor-provider-edit-attribution.md)을 따른다. 일반/공유 입력과 별도 매 입력 전수 대조를 함께 요구한다.
- diff 전체 poll 실패 주입: `mise exec -- zig build test-editor-diff-oom -j2`. 세션 worker와 주입 allocator를 분리하는 이유는 [접힘 좌표 계획의 CI 회귀](plans/editor-fold-points.md)를 따른다.
- 공유 초기 스냅샷: `mise exec -- zig build test-editor-shared-snapshot test-editor-native-snapshot -j2`. [실측·독립 결함 주입](plans/editor-shared-initial-snapshot.md).
- 접힘 변경 범위 재사용: `mise exec -- zig build test-editor-fold-changes test-editor-fold-cache -j2`. [검증·전후 비교](plans/editor-fold-change-reuse.md).
- 접힘 조회 세부 측정: [구간별 비용 측정](plans/editor-fold-query-attribution.md)의 사본 계측·집계·손상 기록 검증 명령을 따른다.

- 접힘 좌표 조회: `mise exec -- zig build test-editor-fold-points test-editor-fold-cache test-editor-incremental-folds -j2`.
- 접힘 후보 정렬: `mise exec -- zig build test-editor-fold-order test-editor-fold-cache test-editor-fold-changes test-editor-fold-points -j2`. [계약과 전후 실측](plans/editor-fold-order-reuse.md)을 따른다.
  실제 좌표 5개와 import 1개를 포함하며, 명시적 test 참조와 개수 가드로 누락을 거절한다.
  전후 비교·공유 집계의 metric 선택과 실패 주입은 [근처 행 조회](plans/editor-fold-points.md)를 따른다.

- 접힘 표식: `mise exec -- zig build test-editor-fold-marks test-editor-incremental-folds -j2`.
  중립 순차 조회와 실제 뷰 게시를 기존 점 조회와 대조한다. 실패 주입·전후 비교 명령은
  [순차 표식 재구축](plans/editor-fold-marks.md)을 따른다.

- 편집·프레임 비용 귀속: `python3 tools/editor-frame-measure/run.py --output <새 외부 경로> --deps "$PWD/zig-pkg"`.
  모든 뷰의 괄호 준비를 완료하고 private 제품 사본에서 구문·접힘·색칠·표시 구간을 측정한다.
  독립 정확성 실행·집계·실패 주입 명령은 [비용 귀속](plans/editor-frame-attribution.md)을 따른다.

- 편집 저장소 비용: `python3 tools/editor-storage-measure/run.py --output <새 외부 경로> --deps "$PWD/zig-pkg" --workloads typing,structure,paste,undo,shared`.
  private 제품 사본의 delta·본문 복사·줄 인덱스·뷰 줄 배열을 분리한다.
  정확성 패스·집계·오염 거절 명령과 한계는 [EW3 실측](plans/editor-storage-cost-measurement.md)을 따른다.

- 명령 팔레트의 실제 한자 후보창: `python3 tools/palette-ime/run.py --output <새 외부 절대경로>`.
  main 제품 코드를 private 사본으로 빌드하고, 읽기 전용 witness와 정상 단축키·외부 HID relay로
  후보창 5회 취소·PNG/OCR·실제 한자 선택·조합 중 닫기·터미널 복귀를 검사한다.
  `--prepare-only`는 사본만 준비하며, `--app <이미 빌드한 앱 실행파일>`은 동일 서명 앱을 재사용한다.
  `--mode diagnostic`은 PNG/OCR 없는 실제 입력 진단이며 `full_validation=false`를 기록한다.
  기본 live 모드의 완료 증거로 사용하지 않는다.
  앱의 화면 기록 권한과 잠금 해제, 외부 relay의 이벤트 전송 권한이 필요하다.
  `python3 -m unittest discover -s tools/palette-ime -p 'test_*.py'`는 판정자의 의미/음성 대조이며
  실제 후보창 증거가 아니다. 산출물과 PNG는 저장소 밖에 둔다.

- 「이전 대화」 창: `mise exec -- zig build test-past-sessions`(차례·거르기·입력 소유·폴더 고르기).
  진짜 앱은 `python3 tools/test-past-sessions-app.py --app <maru-macos-app> --cli <maru> --output <새 절대경로>` —
  격리 HOME 의 가짜 기록과 가짜 `claude`·`codex` 로 열기·거르기·이어 가기·지운 작업 폴더 되살리기를 재고 앱이 그린 화면을 남긴다.
  검색 문맥 범위/실패 원자성: `mise exec -- zig build test-inline-text-input`.
  후보 관측 계약: `mise exec -- zig build test-session-host-cr6d-ime-candidate-evidence`.

## Live Terminal Inspector

`maru session inspect <surface-id> --json [--anonymize]`로 앱의 진단 스냅샷을 읽는다.
GUI는 `⌥⌘I` 또는 View → Terminal Inspector다.
`MARU_OPEN_INSPECTOR=1 MARU_INSPECTOR_TAB=overview`와 기존 `MARU_SCREENSHOT`을
함께 주면 제품 renderer로 캡처한다. 탭 값은 `overview/path/terminal/events`다. `MARU_INSPECTOR_DOCK=bottom`을 추가하면
독립 도크의 하단 배치를 캡처할 수 있다. `top/right/bottom/left/window`를 지원한다.
`mise exec -- zig build test-inspector macos-app-build -j2` 후
`python3 tools/inspector-app/run.py --rounds 10 --output /tmp/inspector-e2e-새경로`로
실제 AppKit·Metal 앱의 적대적 시나리오 10회와 매회 CLI 왕복을 검증한다.
`--start 11 --rounds 10`은 추가 시나리오 11~20(커서·UTF-8 한계·조합·대상 전환·Paused refresh·재열기·도크 공존)을 실행한다.
`--start 21 --rounds 10`은 닫기/재열기·Escape·export·저장 실패·단축키 override/unbind·
UTF-8 포화·가로/세로 크기 기억·잘못된 CLI selector를 추가 검사한다. `--start 31 --rounds 2`는 attached/detached 버튼 hover의 실제 GPU 변경·이탈 복원 픽셀을 검사한다. 전체는 `--rounds 32`다.
커서는 제품 NSView의 mouseMoved 뒤 실제 `NSCursor.current`를 읽어 판정한다.
`--start 33 --rounds 20`은 필드별 데이터 설명 검증이다. 한·영, 다섯 배치와 2x에서
행 선택의 GPU 변화, 이동 전후 Paused JSON 불변, GUI/CLI window ID·수집 상태,
실제 false/0 보존을 검사한다. 각 회차의 `field-before/field-selected/field-moved.png`와
`result.json`에 증거를 남긴다. 앱 빌드가 완전히 끝난 후 실행한다.
백그라운드 포커스 검사의 window delegate fallback 여부는 `focus_transports`에 기록한다.
이 검사는 NSEvent와 native marked-text callback을 사용하며 실제 HID·OS 입력기 검증은 별도다.
계약과 수집 한계는 [Terminal Inspector](terminal-inspector.md)를 따른다.

- `zig build test-session-host-reconnect-read-fence`: macOS Debug·ReleaseFast에서 실제 retirement 준비로
  얼린 runtime의 화면·조회 RPC·maintenance 진입점이 Client를 읽거나 이벤트를 소비하지 않는지 검사한다.
  실제 socket의 이전 부분 프레임을 retirement에서 버리고 새 연결의 같은 stream 번호를 구분하는지,
  이전 connection generation의 조회가 새 연결을 소비하지 않는지도 확인한다. `test-macos-only`에 포함된다.

- `python3 tools/test-runtime-end-pressure.py --cli zig-out/bin/maru --output <새 디렉터리>`:
  격리된 실제 daemon·PTY 두 개에서 큰 초기 snapshot의 수신 완료 대조군과 부분 수신 중 runtime 종료를 비교한다.
  실제 `ended_purge_tracker/PartialFrame` 로그·잘린 payload, sibling PID 유지와 새 controller의 입력·화면 복구,
  runtime 정리를 검사한다. GUI 자동 재접속 검증은 별도다. 실행 전 `zig build`로 CLI를 빌드한다.
- `python3 tools/test-runtime-end-pressure-oracle.py`: 위 검사의 독립 화면 텍스트 판정자 음성 대조군.

- Runtime 종료 tracker close 진단과 정상 cleanup 회귀: `zig build test-session-host-ended-tracker-diagnostics`.
  실제 Client/Slot의 slot identity·tracker identity·부분 전송·stream accounting 오류와 첫 close 보존,
  정상 runtime 종료 cleanup을 Debug·ReleaseFast에서 검증한다. 실제 GUI/원래 장애의 오류 원인 확인은 별도다.

- PartialFrame 뒤 AppKit 종료 정산 진단(외부 소스 복사본, opt-in):
  `python3 tools/remote-restart-app/prepare_partial.py --snapshot <새 절대경로> --dependency-root <동일 web/package.json·bun.lock의 node_modules 보유 checkout> --optimize Debug --nonvisual-diagnostic`
  후 `python3 tools/remote-restart-app/run_partial.py --snapshot <동일 절대경로> --output <새 결과 디렉터리>`.
  캡처를 생략하고 실제 daemon·PTY·AppKit 종료·동일 PID·자원 정리를 확인한다. 결과의
  `normal_quit_verified`와 `validation_scope`를 함께 읽는다. GUI 검증은
  `--nonvisual-diagnostic` 없이 별도 복사본을 준비하여 잠금 해제 상태에서 실행한다.
  기존 결과를 보존한 재실행만 `--reuse-completed-fixture`를 명시한다.
  반대 채택 순서는 준비 명령에 `--adoption-order healthy-first`를 추가한다(기본 `target-first`).
  v2 manifest와 실제 canonical row/job/runtime 관측으로 순서를 확인한다.
  `python3 tools/remote-restart-app/test_partial_order.py`는 합성 계약 검증이고,
  `python3 tools/remote-restart-app/test_partial_oracle.py --artifact <성공한 실제 결과 디렉터리>`는
  그 실제 기록에서 publication 순서·입력·resize·copy·frame·cleanup 누락 변이를 거부하는지 검사한다.

## 에디터 테마 비교 캡처

`mise exec -- zig build macos-app-build -j2` 뒤
`python3 tools/editor-theme-gallery/run.py --output /tmp/maru-editor-theme-gallery-new --typescript-all-presets`로
현재 번들 언어 각각을 네 프리셋으로 촬영하고 TypeScript는 전체 프리셋을 추가 비교한다.
실제 제품 Metal 캡처이며 LSP는 꺼 둔다. 출력은 저장소 밖 새 빈 디렉터리다.
예제·격리·PNG 비교판·원본 및 manifest의 범위는 [도구 설명](../tools/editor-theme-gallery/README.md)을 따른다.
실제 서버를 켠 비교는 같은 도구 설명의 `prepare_lsp.py` → `run_lsp.py --servers-json …` 경로를 쓴다.
초기 Surface와 스모크 예제 입력만 사본에서 준비하고, initialize/didOpen/token 응답을 확인한 뒤 촬영한다.

## 에디터 CLI

`maru editor open 'src/file 한글.zig' -l 42 -c 7`은 macOS 기본 Maru 앱에 파일을
전달한다. `--line`/`-l`, `--column`/`-c`를 지원한다. `maru editor --help`는 명령 목록을 표시한다.
열은 1-based UTF-16이며 `--column`에는 `--line`이 필요하다. 옵션 같은 파일명은
`maru editor open -- -file.zig`로 전달한다. 상대 경로는 CLI의 실제 cwd 기준이며 workspace 밖도
허용한다. 전달 성공은 앱의 파일 열기 성공 ACK가 아니다.

CLI가 PATH에 없다면 `.app/Contents/MacOS/maru install-cli`로 기존 설치 명령을 사용한다.
소스 빌드에서는 `zig-out/bin/maru editor open …`으로 실행한다.

- `mise exec -- zig build test-editor-open-cli` (Debug/`-Doptimize=ReleaseFast`).
- `python3 tools/test-editor-open-cli.py --cli zig-out/bin/maru --output <새 빈 디렉터리>`:
  실제 CLI의 exec argv와 실패 처리. macOS test-only DYLD interposer를 사용하므로 OS 전달은 별도다.
- `python3 tools/test-editor-open-cli-os.py --cli zig-out/bin/maru --app /Applications/Maru.app --output <새 빈 ~/.cache 하위 디렉터리>`:
  실제 CLI argv를 격리 앱에 전달해 OS event와 문서 이동을 검사한다. 기본 handler 선택은 별도다.
- `python3 tools/test-editor-open-cli-adversarial.py --output <새 빈 디렉터리>`:
  경로 인코딩·좌표·중복 옵션·cwd·receiver validation 변이와 정상/동등 대조군.

계약과 한계는 [구현 계획](plans/editor-open-cli.md)을 따른다.

### CLI 도움말 요청

root `maru --help`/`maru -h`는 단독 요청으로 지원한다. `terminfo`와 `control`도
단독 `--help`/`-h`를 지원한다. `host status`, `runtime list/get/end` 뒤에도 같은
도움말 플래그를 쓸 수 있다. get/end 도움말은 ID가 없어도 표시하고, 유효한 ID와
--json/--yes를 함께 적었더라도 작업을 실행하지 않는다. help는 stdout 안내 후 exit 0이다.
잘못된 명령·ID·옵션·중복 옵션은 계속 실패하며 host/runtime의 usage 오류는 기존 exit 2다.
`control --stdio --help`와 `terminfo --clear --help` 같은 동작/help 조합은 거부한다.

`zig build test-cli-failure-contract test-cli-failure-process test-cli-relay`는 도움말의
인자 판정·실제 process 부작용·relay 회귀 검증을 실행한다. 새 help 요청은 cache 생성,
stdin relay, host 시작 및 control socket 연결을 하지 않는다.

`maru --version`(별칭 `maru version`)은 `maru <version>` 한 줄을 stdout 에 쓰고 exit 0이다. 값의 뜻은
[배포 문서의 버전 정책](distribution.md#버전-정책)이 소유한다. 앱·control socket·HOME·cache 없이 답한다.
단독 요청만 받는다 — `--version --help`·`--version extra`처럼 뒤에 무엇이 붙으면 stderr `usage: maru --version`과
exit 1이다. 짧은 플래그(`-V`/`-v`)는 없고 하위 명령(`maru browser --version` 등)은 버전을 따로 내지 않는다.
순수 판정은 `src/cli/version.zig`(`test-cli-failure-contract`), 실제 출력·zon 값 대조·HOME 무변경은
`tools/test-cli-failure-contract.py`(`test-cli-failure-process`)가 검사한다. 같은 스크립트가 `maru mcp` 의 `initialize`
응답 `serverInfo.version` 도 zon 값과 대조한다(같은 `maru_version` 모듈).

### CLI 대상 옵션 단일 지정

실행 요청의 `sessions list --window` 및 `editor lsp trust revoke/forget --volume`는
각 한 번만 지정한다. 같은 값, 0, 앞자리 0, hex 대소문자 등 표기가 달라도 반복 지정은
exit 1이며 소켓 연결·auth·request를 시작하지 않는다. `--option value`와 `--option=value`는
같은 옵션이다. 기존 `maru lsp` 별칭도 같은 계약이다. 옵션 생략과 정상 단일 지정은 유지하며
여러 대상은 별도 호출로 실행한다. 도움말은 기존 계약을 유지한다.

`maru agent-hooks install|uninstall --provider=claude|codex --scope=remote --dir=<절대 경로>`도
각 옵션을 한 번만 지정한다. 같은 값 반복도 기존 usage 오류(exit 2)이며 provider 설정·trust
파일과 로그 디렉터리를 변경하지 않는다. 이 명령은 기존 `--option=value` 문법을 유지한다.
중복 옵션에 `--help`/`-h`를 함께 주면 기존 도움말 선행 판정에 따라 exit 0이며 작업은 실행하지 않는다.

## CLI 실제 프로세스 CI 검증

`maru incidents list [--json] [--limit N]`의 `--limit`도 한 번만 지정한다. 같은 값·기본값·
앞자리 0 반복은 파일 조회 전에 usage 오류(exit 2)다. 기존 공백 문법과 양수 usize 범위,
기본값은 유지한다. help가 중복보다 먼저면 안내(exit 0), 중복 뒤면 오류다.
boolean `--json` 반복은 유지하며 `--limit=N`은 지원하지 않는다.

`maru agent-events --stdio --dir=<절대 경로> [--heartbeat-ms=N] [--resume=spec]`의 값 옵션도
각 한 번만 지정한다. 하나의 resume 목록에서도 파일 이름은 한 번만 지정한다. 같은 이름은
offset과 순서에 관계없이 exit 1이며 서로 다른 파일의 커서는 허용한다. 커서 초기화 실패와
중복은 hello 출력과 로그 정리 전에 종료한다. 값 옵션의 반복은 0 heartbeat·빈 resume와
동일 값도 exit 1이다. `=` 문법과 기본값은 유지한다. 값 옵션 중복보다 먼저 help를 만나면
안내(exit 0), 중복 뒤라면 오류다. 목록 내부 검증은 help가 선택되지 않았을 때만 수행하므로
내부 중복 뒤에 help가 있어도 안내다. boolean `--stdio`의 반복 허용은 유지한다.

native 기록기 집중 검증은 `zig build test-agent-log-writer`이며 기본 test에 포함된다.
실제 다중 프로세스·잠금 holder 종료·부분 쓰기·latency 검증은
`zig build test-agent-log-writer-process`다. Ubuntu CI check도 실행하고
`tests/artifacts/agent-log-writer/`에 argv/종료 상태/진단 및 latency 요약을 남긴다.
테스트 드라이버는 제품에 설치하거나 provider 훅으로 등록하지 않는다.

제품 기록 entrypoint는 `maru agent-hooks record --file=<absolute .ndjson path>`다.
stdin의 완전한 `provider<TAB>payload<LF>` 한 줄을 기존 소유자 전용 0700 디렉터리에
기록한다. POSIX만 인증하며 Windows ACL adapter 전에는 거부한다. 기존 provider에
설치된 훅은 runtime format에 따라 기존 v1 append와 native v2 기록을 선택한다. 순수 계약은 `zig build test-agent-log-record`, 실제
native 훅→제품 CLI 검증은 `zig build test-agent-log-record-process`이며 Ubuntu CI
check에 포함된다. 같은 실제 프로세스 게이트가 format별 local/remote 경로, 잘못된 format의 완전한 stdin drain, 늦은 v1 append와 v2 파일 격리, native 실행 실패 시 fallback 금지를 검사한다. 결과는 `tests/artifacts/agent-log-record/`에만 남긴다.

runtime 소유 format의 PTY 환경 경계는 `zig build test-agent-hook-runtime-format`으로
부모 snapshot·명시 env·사용자 override·중복/빈/미지 값과 v1/v2 선택을 검사한다.
POSIX 기본 test에 포함된다. macOS에서는 실제 PTY fork/exec 자식의 format도 검사하며 Linux에서는 이 물리 PTY case를 skip한다. 하위 PTY API 기본은 v1이며 명시적 v2 persistent 요청은 `runtime_agent_log_format_v1` capability를 협상한 host에만 허용한다.
`zig build test-agent-hook-host-metadata`는 host의 불변 format 저장, attach 확인, upgrade handoff와 실제 PTY 환경을 검사한다. Windows native 기록 활성화를 뜻하지 않는다.
새 macOS GUI runtime은 native CLI·전용 디렉터리·설치 훅 이행이 준비된 경우 v2를 선택하며 구 host에서는 v1을 유지한다. `zig build test-agent-hook-native-default`는 실제 bundle·PTY·설치 명령으로 기존 v1과 새 v2를 함께 검사하고, 일반 파일·심볼릭 링크 CLI에서 GUI/CLI 설치 명령의 바이트가 같은지 대조한다. 설치된 provider 검증은 `python3 tools/test-agent-hook-native-default.py --test <local-reader-test> --cli <maru> --claude <claude> --codex <codex>`로 명시적으로 실행한다. 합성 설정과 읽기 전용 턴을 사용하며 인증 정보와 모델 출력은 결과에 남기지 않는다. SSH 점진 native 전환은 새 GUI runtime의 수신 capability, 현재 훅 설정, 원격 준비 응답과 실제 env 전달이 확인된 새 프로세스만 v2를 선택한다. 기존 v1과 새 v2는 서버당 혼합 스트리머 하나가 함께 읽는다.


native 이행의 binary 수명은 같은 실제 기록 프로세스 게이트가 합성 앱 번들의
동일 경로 atomic 교체·삭제·이동·새 경로로 재생성을 검사한다. 신뢰 갱신과
provider correction 반복 방지는 `test-agent-log-record`에 포함된다.
설치된 Codex를 독립 oracle로 쓰는 검증은 opt-in이다. 먼저 실제 기록 프로세스
게이트를 실행한 뒤 `python3 tools/test-agent-hook-native-trust.py --codex "$(command -v codex)"`
로 `hooks/list`의 세트 전체 해시와 untrusted→trusted→modified→trusted를 대조한다.
합성 CODEX_HOME만 사용하고 모델·로그인·사용자 설정을 호출하지 않는다. Codex가 없는
기본 CI에 새 외부 의존성을 넣지 않는다. 검사한 provider 버전은 결과 stdout에 기록한다.

v2 검증용 reader는 `maru agent-events --stdio --dir=<private-directory> --log-format=v2`로
선택한다. 기본 v1과 혼합하지 않으며
`maru-agent-events-v2` hello/version 2와 `gen` cursor를 내보낸다. 앱 협상과 재접속 수신은 아래 게이트로 검사한다. 준비된 macOS 로컬 runtime의 기본 전환은 구현됐으며 SSH 점진 전환은 아래 혼합 수신·실물 SSH 게이트로 검사한다.
`zig build test-agent-log-stream-process`는 실제 CLI pipe로 generation resume,
시작 정리, 출력 배압 중 append, holder 종료, broken pipe를 검사한다. Ubuntu CI
check에 포함되며 결과는 `tests/artifacts/agent-log-stream/`에만 남긴다.

로그 세대 수신·재접속: `zig build test-cli-failure-contract`가 v1/v2 hello와 cursor의 엄격한 판정, u64 상한, 32개 최대 resume 및 할당 실패 시 이전 목록 보존을 검사한다. `zig build test-macos-app-host-abi`에는 AppSession의 v2 capability 유지·재시작 downgrade 거부 및 실제 pipe의 잘못된 hello/정상 cursor 수신 회귀가 포함된다. 기본 훅을 native로 활성화하는 검증과 Windows 실제 실행을 대신하지 않는다.

`zig build test-ssh-native-profile`은 기존 SSH argv와 새 준비 조건, typed 설치 응답을 검사한다.
`python3 tools/test-remote-agent-native.py --cli <maru> [--old-cli <legacy maru>] [--providers] [--frames-output <private file>]`는 별도 키·HOME·
sshd로 실제 SSH를 실행해 기존/새 프로세스, 환경 전달 차단, 훅 비활성화, 구 CLI와 설치된
합성 provider 훅의 파일·혼합 wire를 대조한다. 사용자 설정·인증 정보는 수정하지 않는다.
기본 하네스는 합성 payload를 사용한다. `--providers`는 설치된 Claude/Codex의 읽기 전용 모델 턴을 명시적으로 실행하고 버전을 기록한다. 실제 macOS 창에서는 `tools/remote-restart-app/prepare.py`로 만든 bundle의 CLI와 앱 실행 파일을 `--providers --gui-providers --gui-app <maru-macos-app> --gui-output <새 디렉터리>`에 전달한다. GUI 준비 뒤 실제 provider를 실행하고 원본 훅·session ID·실행 배지·턴 끝을 대조한다. `python3 tools/remote-restart-app/test_oracle.py --artifact <GUI artifact>`는 그 실제 trace에서 증거를 제거하거나 바꿔 false-positive를 검사한다. `--frames-output`은 실제 SSH wire를 로컬 전용 파일에 저장한다. `zig build test-remote-agent-log-profile -Dremote-native-frames=<private file>`은 그 wire를 제품 GUI의 배지 경로에 재생한다.
혼합 CLI는 `maru agent-events --stdio --dir=<home>/.cache/maru --log-format=mixed`다.
`--providers --provider codex`는 실제 모델 턴을 Codex로 한정한다(생략하면 Claude·Codex 모두).
GUI 증거에도 실제 실행 대상만 기록하며 제외한 provider의 완료를 주장하지 않는다.
이 부분 실행의 변조 검사는 `test_oracle.py --artifact <GUI artifact> --provider codex`로 한정한다.
provider 실패 stdout/stderr는 private GUI 증거 디렉터리에 보존하고 실패 종료 코드 또는
GUI 조기 종료는 완료 표식을 기다리지 않고 거부한다.
`python3 tools/remote-restart-app/test_provider_contract.py`는 완료 표식이 있어도
두 provider의 실패와 GUI의 정상·비정상·신호 종료를 거부하는지 검사한다.
`--gui-runtime-ended --gui-app <maru-macos-app> --gui-output <새 디렉터리>`는 같은
복사본 앱에서 실제 연결 단절 후 observer 준비를 잠깐 기다리게 하고, CLI로 runtime을
종료하여 `candidate_ended`·`ended=1/retry_reserved=0` 정산·시작 GUI 화면·마지막 창의 정상 자동 종료를 검사한다. `--gui-providers`와 동시에 쓰지 않는다.
`python3 tools/remote-restart-app/test_ended_oracle.py --artifact <GUI artifact>`는 실제
로그의 host/runtime·종료 확정·terminal·입력 닫힘·시작 GUI·동일 앱 PID의 정상 종료 증거를 변조해 판정을 검사한다.
옛 frozen/retry 정산과 같은 host의 모순된 terminal summary도 거부한다. 단일 runtime 시나리오는
`window.quit-after-last-window-closed=true`를 명시하고, 닫힌 창의 사후 frame을 기다리지 않는다.
이 시나리오는 원래 host가 연결을 닫은 원인이나 PartialFrame 정책의 검증은 아니다.
`python3 tools/remote-restart-app/test_ended_contract.py`와
`python3 tools/shared-restore-app/test_gui_launch.py`는 화면 없이 판정의 신원·순서·늦은
오류, 성공 결과 게시 시점, 실제 제어 프로세스 정리·보존 및 staged 바이너리 변경 거부를
검사한다. 이 검사들의 통과를 실제 GUI 실행의 통과로 세지 않는다.
profile별 resume는 `1:<name>:<offset>`·`2:<name>:<offset>:<generation>`이며 같은 이름을
다른 profile에 사용할 수 있지만 같은 profile/name 중복은 거부한다. `agent-hooks check-native`
는 두 provider의 준비 응답과 완료 표식을 bounded stdin에서 검증하는 준비 단계 helper다.

macOS의 `zig build test-remote-agent-log-profile`은 실제 AppSession의 SSH 자식 argv에서 최초 연결·v1 재접속·v2 재접속의 로그 namespace와 resume 정합성을 검사하고, hello downgrade 거부 및 cursor pipe 회귀를 함께 실행한다. SSH는 격리된 대역이며 실제 원격 서버·provider 실행 검증은 별도다.

로컬 v2 reader는 `zig build test-local-agent-log-reader`로 실제 AppSession의 명시적
profile 선택·payload cursor·공유 잠금 충돌·같은 크기 교체·소비 뒤 회전·손상된
header 거부와 회전 실패 후 입력 없는 재시도를 집중 검사한다. 초기 tail 위치의 같은 lease 결속은
`zig build test-agent-log-writer`가 검사한다. 전체 앱 ABI에도 같은 fixture가 포함되며,
provider 기본 설치/in-flight 훅 이행과 Windows native 실행은 아직 별도다.

세대 codec 집중 검증은 `zig build test-agent-log-generations`다. 기본 `test`에도
포함되며 header/resume 문법·세대별 offset 조정·snapshot 회전 조건을 OS 중립적으로
검사한다. 파일 잠금·native 기록기와 제품 스트림 실행은 위의 별도 process 게이트가 소유한다.

Ubuntu CI의 `check` 잡은 코드 변경 시 `zig build test-cli-failure-process`를 실행한다.
이 게이트는 실제 stdout pipe와 private 로그로 agent-events의 축소 회전·짧은 파일 교체·
cursor 재접속·정상 절단 및 출력 실패 시 로그 바이트/0600 보존도 검사한다. 시작 시
backlog 정리와 구분하려고 첫 heartbeat 뒤에 로그를 넣으며 provider·SSH·tmux는 실행하지 않는다.
빌드가 전달한 native CLI artifact를 private HOME·cache·socket으로 검증하므로 GUI 권한은
필요하지 않다. 순수 parser 테스트와 별도로 종료 코드·요청 전 부작용·정상 wire를 검사한다.
`tests/artifacts/cli-failure/*.json`은 실패 호출까지 기록하며 기존 `maru-check-artifacts`에
업로드된다. 로컬에서도 같은 build 명령을 사용한다. `python3 tools/test-cli-failure-contract.py
--cli <native CLI> --repeat 5 --output-dir <artifact 폴더>`로 반복할 수 있다.

## 에디터 앱 URL

- `mise exec -- zig build test-editor-app-url`: 순수 URL grammar·bounded startup queue·OOM·encoder corpus.
- `mise exec -- zig build test-editor-app-url-navigation`: 외부 파일의 native 이동·dirty 재사용·특수 파일 거부.
- 위 두 gate에 `-Doptimize=ReleaseFast`를 붙여 최적화에서도 검사한다.
- `python3 tools/test-editor-app-url-adversarial.py --output <새 빈 디렉터리>`: 소스 사본의 변이 5개와 정상/동등 대조군.
- `python3 tools/test-editor-app-url-os.py --app zig-out/Maru.app --output <새 빈 tmp 디렉터리>`: 실제 GUI session에서 exact bundle의 cold/warm 수신·byte caret·문서 identity·잘못된 URL 거부.

URL 예: `maru://open?path=%2Ftmp%2Fmain.zig&line=42&column=7`. 줄·열은 1-based이며
열은 UTF-16 unit이다. 외부 파일도 허용하지만 root 등록이나 trust 승인은 하지 않는다.
계약·구현 상태·실제 OS gate의 한계는 [계획](plans/editor-app-url.md)을 따른다.

Maru 작업에서 사용하는 기본 명령이다.

## WebKit 편집기 자원 검사

- 기본 제품 MergeView 스모크: `mise run test-macos-editor-smoke`.
- 실제 WebContent 귀속·회수 대조군: `mise run test-macos-editor-resources`. 별도 WKWebView 생성 시점·먼저 종료·대상 뷰 보유·PID 재사용·없는 진단 getter를 검사한다. 보유 대조군의 하위 스모크 실패는 예상 결과이며 상위 검증 명령은 이를 확인하고 성공한다.
- 진단: `zig-out/maru-macos-editor-smoke/editor.summary.txt`, `zig-out/editor-webcontent-attribution/latest.json`과 실행별 하위 폴더. 대상 PID·시작 시각·회수 시간·오류를 남기며 CI는 실행 attempt별 artifact를 보존한다. 제품 앱에는 테스트 전용 PID getter를 넣지 않는다.

## 도구

- 도구 설치/선택: `mise install`
- Zig 버전 확인: `zig version`
- mise가 선택한 Zig 확인: `mise current zig`
- Bun 버전 확인: `mise current bun`. `.mise.toml` 이 단일 출처다(현재 1.4.0) — `web/` 과 `packages/` 가 같은 툴체인을 쓴다.

테스트된 Zig 버전은 정확히 `0.17.1`이다(`.mise.toml`, `build.zig.zon`의 `minimum_zig_version`). 표준 라이브러리와 빌드 API는 Zig 버전에 따라 달라지므로, 다른 스냅샷/커밋에서는 빌드가 깨질 수 있다. 빌드가 std API 불일치로 실패하면 먼저 `mise current zig`로 정확한 버전을 확인한다.

### Maru 테스트 runner

`zig build test`와 이를 호출하는 `mise run test`는 프로젝트의 `tools/simple_test_runner.zig`를 모든 Zig test artifact에 명시적으로 주입한다. Zig 0.16 기본 Build runner의 `--listen=-` IPC 경로가 일부 macOS 환경에서 stdin `EndOfStream`으로 종료되는 문제를 피하기 위한 것이다.

- runner는 `builtin.test_functions` 전체를 실행하고, 테스트별 testing allocator 누수·error log·실패를 exit code로 반환한다. 예외 하나: `MARU_TEST_SKIP_PREFIX`(CSV, 이름 머리 일치)가 걸린 테스트는 `FILTERED`로 찍고 실행하지 않는다 — `MARU_TEST_KEEP_PREFIX`가 그 예외의 예외다. `MARU_TEST_KEEP_ONLY_PREFIX`(CSV)는 반대로 그것으로 시작하는 테스트만 돌린다 — 루트만 다른 바이너리가 다른 바이너리의 테스트를 통째로 다시 도는 번짐을 자기 몫만 남기고 끊는 용도(예: `client_external_rx_read_test_support`). macOS 전용이고, argv가 아니라 env인 이유는 fixture 판정자들이 `_NSGetArgc()`로 «fixture 게이트인가»를 판단하기 때문(`tools/simple_test_runner.zig` 주석이 단일 출처). 현재 유일한 사용처는 `file explorer` 잡의 app-host-abi 바이너리로, `session_host.shutdown_admin_connector.` 하나만 건너뛴다 — 실 프로세스 스모크가 샤드 넷과 동시에 뜨면 5 초 안에 못 떠서, 샤드 뒤 fresh 체인에서 혼자 돈다(`build.zig` 주석이 단일 출처). 나머지 `session_host.*` 판정자는 샤드에서 돈다 — `session host macOS (Debug)` 잡은 main push 전용이라 그것만으로는 PR 에서 핵심 판정자 951 개가 비었고(2026-10-01 대조), 단일 프로세스의 고정 순서는 판정자 사이의 전역 상태 누수를 못 본다. 따라서 `zig build test`의 의존 artifact 범위, test filter, 실패 판정은 줄지 않는다.
- `MARU_TEST_KEEP_ONLY_CONTAINING`(macOS 전용, **줄바꿈**으로 나눈다)은 이름에 그 글자가 **든** 테스트만 돌린다 — `addTest` 의 `.filters` 와 같은 부분 문자열 규칙이다(시험 이름에 쉼표가 흔해 CSV 가 아니다). 이름 없는 `test` 블록은 빠지고, 빠진 이름은 줄마다 찍지 않고 끝에 개수만 남긴다. 하나도 안 남으면 빨개진다. 쓰는 곳은 아래 [앱 판정자는 스위트로 센다](#앱-판정자는-스위트로-센다)다.
- **위 선택 변수는 `zig build` 를 부르는 셸에 걸어도 먹는다** — 예: `MARU_TEST_KEEP_ONLY_PREFIX='app_host_abi.test.W9d,web_osr.test.W9d' zig build test-macos-app-host-abi` 는 샤드 넷에서 그 31 개만 돈다(나머지 6,785 개는 `FILTERED`). 스텝이 **자기 값을 심은** 변수(`build.zig` 의 `setEnvironmentVariable`)는 호출자 값보다 이긴다 — 샤드 스텝의 `MARU_TEST_SKIP_PREFIX`, fresh 스텝들의 `MARU_TEST_KEEP_ONLY_PREFIX` 가 그렇다. 이름 목록의 단일 출처는 `tools/test_runner_selection_env.zig` 다(러너와 빌드가 함께 import).
  - ⚠️ **Zig 0.17 에서 한 번 끊겼다**(2026-10-21 리뷰 보고: 좁힌 실행이 6,834 개를 다 돌았다). 0.17 은 `build.zig` 를 configurer 프로세스로 돌려 그래프를 파일로 캐시하는데 그 캐시 키에 env 가 없고, `setEnvironmentVariable` 은 그때의 env **전체**를 그 파일에 복사해 make 단계가 그 사본만 쓴다. 그래서 env 를 심는 run 스텝은 **처음 설정한 셸의 env 를 되풀이**했다 — 호출자 변수가 사라지고, 거꾸로 변수를 건 셸에서 처음 설정하면 이후 안 건 실행이 좁혀진 채 돈다. 지금은 `build()` 가 설정 캐시를 쓰지 않게 해(`build/support.zig` `configureFromCallerEnvironment`) 매 실행 지금 셸의 env 로 다시 설정한다. 대가는 `zig build` 한 번에 약 0.3 초(실측 `zig build -l` 0.06 → 0.37 초).
  - **좁힌 실행은 캐시를 주고받지 않는다.** 결과를 캐시하는 run 스텝(`expectExitCode` 류 — 예: `test-session-host`)은 물려받은 env 를 캐시 키에 넣지 않으므로, 선택 변수가 하나라도 걸린 실행에서는 테스트 바이너리를 도는 run 스텝을 «부작용 있음»으로 바꿔 늘 돌고 결과를 캐시에 쓰지 않게 한다(`uncacheTestRunsWhenNarrowed`). 변수가 없으면 캐시는 그대로다.
  - 한계: 좁히면 **그 prefix 에 맞는 테스트가 하나도 없는 바이너리**는 `keep-only prefix kept no tests` 로 빨개진다(오타 가드 — 바이너리 하나는 «다른 바이너리에는 있었나» 를 모른다). `test-macos-app-host-abi` 는 샤드 뒤 fresh 사슬의 첫 바이너리(`external_tty`, 8 개)에서 그렇게 멈춘다 — 샤드 결과는 그 앞에 다 찍힌다. 샤드 하나에 몫이 0 개면 `shard ran no tests` 도 같은 이유로 빨개진다. 0.16 때도 같았다. 샤드 뒤의 골라 세기([앱 판정자는 스위트로 센다](#앱-판정자는-스위트로-센다))도 좁힌 만큼 수가 모자라 빨개진다.
- `MARU_TEST_SHARD="i/n"`(macOS 전용)은 컴파일된 테스트를 **이름 해시 mod n**으로 나눠 이 프로세스는 자기 몫만 돌린다
  (인덱스가 아니라 이름인 이유: 테스트가 하나 늘 때 남의 배정이 밀리면 실 프로세스 스모크가 한 샤드에 몰린다 — 2026-09-10 에 CI 를 세 번 막았다). 같은 바이너리를 n번 띄우는 용도라 컴파일은 한 번이고, 러너의 pid 루트 격리가 샤드마다 다른 session-host 네임스페이스를 준다. prefix 필터 뒤에 적용되므로 `kept`·`filtered` 가드와 `--maru-expect-tests`(컴파일 수)는 샤드와 무관하다. 다른 샤드의 몫은 줄을 찍지 않고 끝에 `shard i/n: N tests belong to other shards.`로 요약한다. 샤드가 하나도 안 돌리면 빨개진다. `--maru-expect-passed`와는 함께 쓰지 않는다(그쪽은 한 프로세스가 다 돌았다는 전제). `test-macos-app-host-abi`가 4샤드로 돈다(`build.zig`의 `macos_app_host_abi_shards` — CI 실측 4샤드 172초, 3샤드 249~272초; 부하에 약하던 반복 횟수 대기는 벽시계 마감으로 바꿨다). 샤드 넷은 **run 스텝 하나 안에서** `tools/run-test-shards.sh`가 동시에 띄운다 — Zig 0.16 빌드 러너는 stdio를 물려받는 run 스텝을 stderr 잠금으로 전역 직렬로 돌리므로(run 스텝 넷은 차례로 돈다) 병렬은 스텝 안에서 해야 한다. 각 샤드 줄에는 `[shard i/n] ` 접두가 붙는다.
- runner는 첫 테스트 전에 **무시(`SIG_IGN`)로 물려받은 SIGINT·SIGQUIT를 기본 처분으로 되돌린다**(`restoreInheritedIgnoredSignals`; 다른 처리기는 건드리지 않는다). `tools/run-test-shards.sh`의 `… &`나 `mise run check &`처럼 비대화형 셸의 비동기 목록으로 뜬 테스트 프로세스는 그 두 신호가 무시 상태로 오고, 셸 쪽 `trap - INT QUIT`로는 못 되돌린다(아래 §테스트가 끝나지 않을 때와 같은 POSIX 규칙 — macOS `/bin/sh`로 실측). 무시 상태가 남으면 `external_tty`가 설계대로 raw 진입을 거부해 그 부류 판정자가 죽는다(2026-09-30 실측: 샤드 실행에서 19개). 샤드 래퍼 아래에서 이 복원을 재는 판정자는 app-host-abi 바이너리에 있다 — 바이너리를 직접 돌리면 무시가 안 물려와 늘 초록이므로 판정력은 래퍼 실행에 있다.
- runner는 **fork된 판정자 자식의 panic에서 DWARF를 읽지 않는다**(`testRunnerPanic`). 메시지는 그대로 쓰고 스택은 libc `backtrace_symbols_fd`로 함수 이름까지만 찍은 뒤 기본과 같은 `abort()`(SIGABRT)로 끝낸다 — 기본 처리기는 소스 위치를 붙이려고 Debug 집계 바이너리(147 MB)의 line table을 통째로 파싱해 자식 하나에 2~3초였다(2026-10-01 실측). runner가 띄운 프로세스 자신의 panic은 기본 그대로(전체 트레이스)이고, 자식도 전체 트레이스가 필요하면 `MARU_TEST_CHILD_PANIC_TRACE=1`. 자식 stderr에서 스택 내용이나 `panic:` 접두를 대조하는 판정자는 두지 않는다 — 메시지 일부만 본다.
- runner는 **판정자마다 번호를 바꾼다**(`maru_test_generation` = `builtin.test_functions` 안의 위치 + 1, 각 판정자를 부르기 직전). 판정자들은 한 프로세스의 전역을 나눠 쓰므로, 앞선 판정자가 올려 두고 안 되돌린 전역이 실행 순서에 따라 뒤 판정자를 깰 수 있다 — 그런 전역은 쓸 때 이 번호를 함께 적고 읽을 때 번호가 다르면 「없음」으로 본다(사례: `session_host/client.zig`의 UI 프레임 도장 — 2026-10-01 선언 순서가 바뀌자 남은 도장이 판정자 넷을 깨뜨렸다, `session_host/client_slot.zig`의 이벤트 해제 post snapshot. 번호를 읽는 단일 출처는 `client.zig`의 `currentTestGeneration`). 제품 코드는 `@hasDecl(@import("root"), "maru_test_generation")`로 읽어, 이 runner가 아닌 곳(제품 빌드·기본 runner)에서는 0이고 링크도 깨지지 않는다(weak extern은 macOS 링커가 undefined symbol로 거절한다 — 실측).

  ⚠️ **러너가 끝에 `tools/clean-tmp-fixtures.sh` 를 부른다.** 테스트 **216 곳**이
  `/tmp/maru-<태그>-<pid>` 를 만드는데 `deleteTree` 로 치우는 곳은 **18 곳**뿐이라 나머지가 쌓인다 —
  실측 2026-09-10 에 **32,762 개 · 47.4 GB** 였다. pid 는 돌고 도므로 남은 디렉터리가 다음 실행과
  **이름이 겹쳐** 간헐 실패도 만든다.

  **거두는 규칙은 그 도구가 소유한다** — 여기에 옮겨 적지 않는다. 규칙은 자라고(2026-09-11 에
  `maru-t<pid>` 를 읽는 가지가 하나 더 붙었다) 복사본은 그때마다 낡는다. 무엇을 지키고 무엇을
  거두는지는 `tools/clean-tmp-fixtures.sh` 의 주석이 단일 출처다 — 한 줄 요약만 두면,
  **`maru-<숫자>`(실 세션 host 루트)와 살아 있는 pid 의 자리는 건드리지 않는다.**

  ⚠️ 그 도구는 **「개발 머신용」으로 만들어졌는데 아무도 안 불러** 47.4 GB 가 쌓였다 — 빠진 조각은
  규칙이 아니라 **자동 호출**이었다. 못 찾으면 러너가 **소리 내어** 알린다(조용히 넘어가면
  「돌았는데 없었다」와 「안 돌았다」가 구분되지 않는다). 손으로 부를 때는 `--dry-run` 이 있다.

  ⚠️ **「헬퍼로 옮기면 해결된다」는 오판을 막아 둔다**(2026-09-10 · 사용자 질문으로 갈렸다).
  픽스처 헬퍼(`mkdtemp` 류 고유 이름)가 고치는 것과 안 고치는 것이 다르다.

  | | 헬퍼로 고쳐지나 |
  | --- | --- |
  | 디렉터리가 **쌓인다** | **아니다.** 자식이 죽는 경로에서는 헬퍼를 써도 `defer` 가 안 돈다 — 그 몫은 위 스윕이 받는다 |
  | **pid 이름 충돌**로 인한 간헐 실패 | **그렇다.** 고유 이름이면 사라진다 |

  그리고 216 곳이 `/tmp` 를 직접 쓰는 이유는 게을러서가 아니다 — **172 곳(80%)이 소켓·데몬·host**
  관련이고, 유닉스 소켓 경로는 **`sun_path` 104 바이트**를 못 넘는다. `std.testing.tmpDir` 은
  `.zig-cache/tmp/<랜덤>` 아래라 워크트리 경로까지 합치면 그 한계를 넘는다(이 저장소가 겪은
  `SocketPathTooLong` 이 그것이다). 소켓이 없는 자리는 **이미 `tmpDir` 을 443 곳에서 쓰고 있다**.

  **그래서 지금은 옮기지 않는다.** pid 충돌이 실제로 얼마나 아픈지 **안 쟀고**(같은 이름은
  덮어써져 디스크에 흔적이 안 남는다), 비용은 216 곳 중 172 곳이 경로 길이까지 지켜야 하는
  일이다. 충돌로 보이는 간헐 실패가 실제로 나면 **그때 증거를 들고, 아픈 자리부터** 옮긴다.
- 제품 artifact 경로를 전달해야 하는 전용 테스트는 `/usr/bin/env` wrapper로 test binary를 직접 실행하고 exit code `0`을 요구한다. 이 경로도 `enableTestRunnerMode()`를 호출하지 않아 IPC listener를 다시 도입하지 않는다.
- 이 설정은 fuzz server protocol을 대체하지 않는다. Maru의 기본 test graph에는 fuzz test가 없으며, fuzz를 도입하면 server-mode runner 지원을 별도 gate로 추가해야 한다.
- Zig를 올리거나 upstream IPC 경로를 재검증할 때는 custom runner를 제거한 상태의 `zig build test`와 CI를 먼저 green으로 만든 뒤에만 이 우회를 삭제한다.

### 테스트가 끝나지 않을 때 — 하네스가 자식을 못 거두는 형태

**증상**: `zig build test`가 출력 없이 안 끝난다. `ps`로 보면 test 바이너리가 **CPU 0%로 정지**해 있고,
그 자식 셸이 **코어 하나를 100% 태우고** 있다. 부모를 Ctrl-C로 끊으면 자식은 고아로 남아 계속 돈다.

**진단**: 멈춘 pid에 `sample`을 걸면 어느 테스트의 어느 syscall인지 바로 나온다.

```sh
sample <pid> 1 -f /tmp/hang.txt && grep -E "test\.|__wait4|__kevent" /tmp/hang.txt | head
```

**실측(2026-08-26)**: 이 트리에 그렇게 멈춘 test 바이너리가 5개(최고 16시간 30분), 그 자식 스핀 셸이
26개 쌓여 CPU 약 1,020%(16코어 중 6.4코어)를 태우고 있었다. 스택은 전부 같은 곳을 가리켰다 —
`cli.ssh.expectNotifyLifecycle` → `__wait4`.

**원인**: `fork`는 부모의 signal disposition을 자식에게 물려주는데, **셸은 진입 시점에 이미 무시
(`SIG_IGN`) 상태이던 시그널을 `trap`으로 다시 잡지 못한다**(POSIX Shell Command Language §2.11).
그래서 부모가 SIGINT를 무시하고 있으면 자식 셸의 `trap … INT`가 무력화되고, 셸은 신호를 받아도 죽지
않는다 — 하네스의 `while :; do :; done`이 남고 `waitpid(…, 0)`은 영영 안 돌아온다.

**왜 간헐적이고, 왜 CI에서 안 잡혔나.** 갈림은 딱 하나다 — **셸을 띄우는 프로세스의 SIGINT가 무시
상태인가**. 포그라운드로 돌리면 `SIG_DFL`이라 통과하고, 백그라운드 잡(`&`)으로 돌리면 POSIX가
SIGINT/SIGQUIT를 무시로 만들므로 그 경로에서 재현된다. 같은 커밋이 어떤 날은 초록이고 어떤 날은
영영 안 끝나던 이유가 이것이다.

**규율 — 자식 프로세스를 기다리는 테스트 하네스는 둘 다 지킨다.**

1. **exec 직전에 disposition을 기본으로 되돌린다.** 안 되돌리면 자식이 부모의 무시 상태를 물려받는다
   (`src/cli/ssh.zig`의 `restoreDefaultSignals`).
2. **무한 `waitpid(…, 0)`을 쓰지 않는다.** 데드라인을 걸고, 넘기면 자식을 `SIGKILL`로 걷어낸 뒤
   **실패로 보고한다**(`waitpidWithin`·`reapRunaway`). 원인이 무엇이든 **테스트는 끝나야** 무엇이
   틀렸는지 볼 수 있다 — 멈춰 서면 실패조차 못 하고 빌드 전체가 인질이 된다.
   **스레드도 같다** — 테스트 안의 상대 스레드가 기한 없는 `read`로 요청을 기다리면, 요청을 보내기 전에
   실패한 메인이 그 스레드를 `join`하며 실패가 영원한 멈춤이 된다(2026-09-30 실측: C2 RPC family 판정자가
   샤드 실행에서 한 시간). 상대 스레드는 **자기 fd**에 `SO_RCVTIMEO`를 건다(`remote_runtime.zig`의
   `runC2TypedFamilySocket`).

**뒤처리**: 이미 쌓인 고아를 걷어내려면 부모가 죽은 스핀 셸을 찾아 죽인다. 부모가 아직 살아 있는
쌍은 **자식만 죽여도 된다** — `waitpid`가 풀려 부모가 스스로 끝난다.

```sh
ps -Ao pid,ppid,command | grep "[b]egin_notify" | awk '{print $1}' | xargs kill -9
```

### 파일 하나만 돌린다 (개발 루프 전용)

방금 고친 파일의 test만 보고 싶을 때 `zig build test` 전체를 돌리지 않는다. **`zig test <파일>`로 그 파일의 test 만 따로 컴파일·실행할 수 있다.**

```sh
zig test src/session/agent_hook_command.zig
```

실측(2026-08-22)이 이 절을 쓰게 만든 이유다. `src/session/agent_hook_command.zig`는 480줄에 test 16개인데 **전용 gate가 없다** — `check-agent-hook-command`는 실제 셸을 때리는 별개 통합 스크립트이지 이 test들을 돌리는 것이 아니다. 그래서 그 16개를 보는 유일한 방법이 전체 실행이었다.

| 방법 | 실측 |
|---|---|
| `zig test src/session/agent_hook_command.zig` | **6.5초**, `All 56 tests passed.` (import한 `agent_hook_event.zig` 포함) |
| `zig build test` | **12분 19초**, `127/127 steps succeeded`(2026-08-26 실측, CPU 111%). 2026-08-22에는 "20분+ 출력 0바이트로 완주 실패"로 적혀 있었는데, **그 완주 실패의 원인은 캐시도 디스크도 아니었다** — 하네스가 자식 셸을 못 거두고 `waitpid`에서 멈춘 것이다(위 [테스트가 끝나지 않을 때](#테스트가-끝나지-않을-때--하네스가-자식을-못-거두는-형태)). 디스크가 찬 것은 그렇게 멈춰 있는 동안의 결과이지 원인이 아니다. 같은 날 그 hang이 살아 있고 그 자식 스핀 셸들이 코어를 태우던 상태에서 잰 값은 **31분 08초**, CPU 53%였다 — 두 값의 차이는 hang 수정과 유령 프로세스 정리가 **함께** 만든 것이고 각각의 몫은 따로 재지 않았다 |

**어디까지 되는가.** 전이적으로 상위 디렉터리(`../`) import이 없어야 한다 — Zig는 root 파일의 디렉터리를 module 경로로 잡으므로 `../`가 하나라도 끼면 `error: import of file outside module path`로 멈춘다. test를 가진 466개 중 직접 `../` import이 없는 후보가 **346개**이고, 그 후보에서 5개마다 하나씩 뽑은 표본 70개를 실제로 컴파일해 보면:

| 구획 | 표본 | 단독 컴파일 가능 |
|---|---:|---:|
| `src/platform/` 밖 | 29 | **26 (90%)** |
| `src/platform/` 아래 | 41 | 17 (41%) |

즉 **`src/platform/` 밖이면 대개 그냥 된다.** `platform/macos/session_host` 계열은 절반 이하이지만, 그쪽은 이미 focused gate가 촘촘하다(`test-session-host-*`). 이 절이 메우는 것은 **gate가 없는 주변부 파일**이다.

⚠️ **gate 증거로 쓰지 않는다.** 이 경로는 위의 `tools/simple_test_runner.zig`가 아니라 Zig 기본 runner로 돌아서 판정 기준(테스트별 누수·error log·exit code)이 같지 않고, 의존 artifact 범위도 다르다. 아래 `--test-filter` 경고와 같은 이유다 — 빠른 확인용이고, PR 증거는 `mise run check`나 해당 focused gate가 만든다.

**테스트 로그는 `grep FAIL`로 판정하지 않는다.** 러너는 크래시를 `FAIL`로 안 찍고 `Segmentation fault`로 찍으며, 그때 **그 바이너리 자신의 요약줄이 없다** — 실제로 그렇게 세그폴트가 한 커밋에 실려 밀렸다(2026-08-23, 편집기 ⌘F 슬라이스). 대신:

```
zig build test > /tmp/t.log 2>&1;  mise run test-verdict /tmp/t.log
```

`tools/test-verdict.sh`가 러너의 비-0 종료 경로 전부(`failed`·`leaked`·`errors were logged`·focused-selection)와 빌드 실패·컴파일 오류·OOM kill을 보고, **진행 번호가 총계에 못 닿은 바이너리**를 따로 짚는다(크래시는 그렇게 드러난다). 실패가 있으면 0이 아닌 코드로 끝나므로 `&&`로 이어 쓸 수 있다.

**`N/N`은 완주일 뿐 통과가 아니다** — 실패한 테스트도 진행 번호를 올린다. 통과 여부는 러너 요약줄(`All N tests passed.` / `N passed; M skipped; K failed.`)이 말하고, 정식 게이트는 `mise run check`다.

## 빌드와 테스트

- 프로젝트 검색 앱 owner: `zig build test-editor-project-search-owner`는 현재 창의 root·문서·논리 IME·무효화·감시 확인 후 실제 helper 실행을 검사한다. [owner 연결과 남은 제품 gate](plans/editor-project-search-owner.md)를 본다.
- 프로젝트 검색 경로 점유 진단(opt-in): `python3 tools/editor-project-search/path-occupancy-audit.py --worker zig-out/bin/maru-project-search-worker --rg zig-out/ripgrep/rg --output zig-out/editor-project-search-path-occupancy`. 먼저 `zig build prepare-ripgrep editor-project-search-worker`로 고정 helper와 probe를 준비한다. `latest.json`/run별 `report.json`을 남기며 0=계약 충족, 1=결함, 2=검증 불완전이다. 저장된 철자·논리 경로·실행 오류를 구분하는 opt-in 진단이다. 미재현/미지원 파일시스템을 성공으로 취급하지 않는다. 폴더 별칭·glob/예산 제외·root 밖 링크·hardlink 교체를 대조하며 [경로 처리와 남은 검증](plans/editor-project-search-owner.md)를 본다.

- 승인한 프로젝트 검색 기반: `zig build prepare-ripgrep`은 offline 공식 사본을 검증·universal helper를 준비한다(macOS). `zig build test-editor-project-search`는 argv/JSON/분할/OOM 경계를 검사한다. 실제 helper 검증은 `zig build test-macos-project-search-adapter -Doptimize=ReleaseFast`이며 macOS-only CI에도 연결된다. `zig-out/editor-project-search-adapter/latest.json`과 고유 `run-*/verification.json`을 남긴다. `macos-app-bundle`이 helper·notices·서명을 묶는다. 제품 worker/도크 완료의 증거가 아니며 [채택 구성과 단계](plans/editor-project-search.md)를 본다.


- 프로젝트 검색 후보의 opt-in 실측: `zig build editor-project-search-probe -Doptimize=ReleaseFast` 후 `python3 tools/editor-project-search/probe.py --native zig-out/bin/maru-project-search-probe --output zig-out/project-search-probe-<새이름>`. 설치된 rg와 실제 합성 파일을 사용하며 기본 CI/제품에는 연결하지 않는다. `verify.py`는 같은 인자로 전체 일치 범위를 대조하고, `compare.py`는 후보별 첫 결과·전체 시간·자식 프로세스 RSS를 비교한다. 성능 측정은 빌드/스트레스와 분리한다. 명령·결과·미검증 항목은 [검색 설계](plans/editor-project-search.md)를 본다.
  수정 전 바이너리를 보존했다면 `verify.py`·`compare.py`에 `--baseline-native <수정전바이너리>`를 추가해 같은 자료의 전체 범위·비용을 대조한다. 비교기는 경로를 정렬해 수정 전후에 같은 순서로 읽고, 바이너리 해시를 각각 남긴다.
- 터미널 스크롤백 PCRE2 검색의 soft-wrap·hard break·UTF-8 셀 좌표·스크롤백 재배치·역추적 한도를 집중 검증: `zig build test-terminal-regex`. 코어 테스트 6개를 개수로 고정한다(`test-editor`는 터미널 코어 테스트를 포함하지 않는다). macOS 찾기 UI·실제 원격 호스트 테스트는 기존 `test-macos-app-host-abi` 스위트가 소유한다.
- 에이전트 훅 **배선**(설치·모드·상태·원격 프레임)만 잰다: `zig build test-agent-hook-wiring` (app_session 그래프에 «훅» 필터 — 34개). 원격 축 전체(원격 훅 설치 → 스트리머 → 배지)의 **실기 e2e** 는 `sh tools/remote-scm/remote_agent_e2e.sh <out.png>` — 게이트가 아니라 수동 검증 도구다(사용자 `claude` 로그인·`~/.local/bin/maru` 가 이 빌드·`~/.claude/settings.json` 을 실제로 고친다는 전제, 머리말 참조). 훅 커맨드 자체는 `zig build check-agent-hook-command`(실제 `/bin/sh`, 계약 23 — 로컬·원격 두 자리와 경로 탈출 없음까지).
- Notification Center release 앱 경로의 closed mode, 격리 root, 실제 delegate→attach 결과 결속과 상속 socket receipt/cleanup을 검증: `zig build test-session-host-notification-app-scenario`.
- Notification Center release callback/attach pure owner의 exact request/route/time 결속을 검증: `zig build test-session-host-notification-scenario-receipt`.
- Notification Center app receipt의 canonical pipe payload strict parse, helper-click/identity/kind/deadline 재결속과 absent `0600` exclusive publication을 검증: `zig build test-session-host-notification-app-receipt`.
- Notification Center app/helper process composition의 단일 deadline, child/OS 시도 선기록, 성공한 exclusive receipt만의 소유권, receipt→request→helper→app→root 역순 cleanup과 exact retry authority를 검증: `zig build test-session-host-notification-process-owner`.
- Notification Center release app을 ambient environment 없이 격리 `/s`·`/h`와 framed duplex fd 3 하나로 실행하고 exact cleanup command/receipt와 process-group 권위를 보존하는 경계를 검증: `zig build test-session-host-notification-app-child`.
- Notification Center app/helper 실제 child를 단일 absolute deadline과 UUID-derived `0700` root에 결합하고, 정상 app exit 뒤 exact `/s`·`/h`만 제거하며 예상 밖 sibling에는 fail-close하는 concrete adapter를 검증: `zig build test-session-host-notification-concrete`.
- 별도 signable AX helper의 실제 `print` LF를 포함한 canonical click receipt, nonce/timeline 결속, closed argv/environment, bounded stdout/stderr와 typed Accessibility/Aqua provisioning exit를 검증: `zig build test-session-host-notification-helper-receipt && zig build test-session-host-notification-helper-child`.

- signed-upgrade 릴리스 증거 하네스의 canonical v2 writer·UUID/runtime-count 정책과 제품 executable compile만 빠르게 검증(macOS, 서명 아티팩트 불필요): `zig build test-session-host-signed-upgrade-harness`.

- candidate evidence와 네 local attestation bundle의 atomic durable aggregate handoff 및 격리 APFS 실측: `zig build test-session-host-release-adapter-candidate-aggregate-handoff` (Debug·ReleaseFast에서 harness-owned 임시 루트만 사용하며 실제 앱 session-host 상태나 프로세스는 건드리지 않는다).
- baseline evidence와 authored manifest의 atomic stage-3 durable handoff 및 APFS 실측: `zig build test-session-host-release-adapter-candidate-preparation-handoff` (Debug·ReleaseFast에서 harness-owned 임시 루트만 사용한다).
- retained stage-3 preparation을 새 final-address owner가 다시 열어 canonical 의미와 trusted release context를 결속하고 APFS 비용을 재는 집중 gate: `zig build test-session-host-release-adapter-candidate-preparation-reopen` (Debug·ReleaseFast actual filesystem을 사용하되 실제 앱 session-host 상태·GitHub release·자격증명은 건드리지 않는다).
- 재인증한 current draft를 기존 publication graph의 ready draft authority로 채택하는 집중 gate: `zig build test-session-host-release-adapter-github-draft-adoption` (Debug·ReleaseFast에서 role/context/current identity, final-address·alias와 독립 owner 수명을 검증하며 credential·child process·remote mutation은 실행하지 않는다).
- candidate prerequisite부터 baseline·manifest author·durable preparation retained commit까지 한 owner로 닫는 집중 gate: `zig build test-session-host-release-adapter-candidate-stage3-preparation-product` (Debug·ReleaseFast에서 reducer와 concrete production 조립을 검증하고, actual filesystem의 harness-owned canonical evidence/manifest로 durable handoff를 실행한다. ReleaseFast 성공 20회는 local promote·fence·retained close·source cleanup·전체 경계의 median·p95·max, 실패 수, parent FD delta와 residue를 canonical diagnostic JSON으로 남긴다. prerequisite·baseline·manifest 시간이나 GitHub 원격 latency는 이 수치에 포함하지 않으며 실제 앱 session-host 상태·GitHub release·credential을 건드리지 않는다).
- stage-3 product를 exact `prepare-candidate` validator command와 audit-aware sealed driver에 연결하는 집중 gate: `zig build test-session-host-release-adapter-candidate-stage3-preparation-command` (Debug·ReleaseFast에서 closed options/bootstrap/dispatch, exact-one token/product call, local-vs-audit cleanup, closed exit code와 redacted stderr, 실제 최장 argv 수집 상한을 검증한다. harness-owned fixture만 사용하며 실제 앱 session-host 상태나 GitHub release를 건드리지 않는다).
- upgrade-B fresh-process stage-3 contract/bootstrap 집중 gate: `zig build test-session-host-release-adapter-contract && zig build test-session-host-release-adapter-executable-bootstrap` (`prepare-profile-candidate`의 exact 19 option/value pair, profile·predecessor·timing scalar 입력 금지, 모든 pathname의 disjoint와 protected context/runner→pinned CLI ordering을 Debug·ReleaseFast에서 검증한다. bootstrap 실패는 token/profile environment/filesystem/network를 읽기 전에 닫히고, 성공한 validator arm만 profile driver로 넘긴다).
- upgrade-B fresh-process stage-3 driver 집중 gate(macOS): `zig build test-session-host-release-adapter-profile-stage3-preparation-command` (§11.95 bootstrap 하나에서 profile 환경→candidate prerequisite→두 격리 workspace→predecessor manifest→source/Zig authority→signed upgrade→role-B durable preparation→timing artifact retained close를 잇고, 모든 fail-index의 local/audit 분류·역순 best-effort 정산·borrowed input 0을 Debug·ReleaseFast에서 검증한다. 별도 product gate의 2026-09-08 로컬 APFS 실측은 ReleaseFast 40회 median 5.383ms, p95 7.198ms, max 8.331ms, 실패 0, parent FD delta 0, staging residue 0이었다. 이 값은 harness-owned manifest→durable preparation→timing retained close만 재며 protected B tag의 실제 signed/GitHub latency와 workflow 배선은 후속이다).
- retained aggregate를 다음 process-equivalent owner가 다시 열고 네 local bundle을 fixed artifact role에 semantic bind하는 집중 gate: `zig build test-session-host-release-adapter-candidate-aggregate-reopen` (Debug·ReleaseFast actual filesystem과 fake verifier를 사용하며 실제 GitHub release·token·앱 session-host 상태를 건드리지 않는다).
- post-publish aggregate cleanup의 crash-recovery 집중 gate: `zig build test-session-host-release-adapter-candidate-aggregate-cleanup-recovery` (Debug·ReleaseFast pure reducer와 harness-owned actual filesystem을 함께 실행한다. intent publication부터 final parent sync까지 20개 checkpoint에서 첫 process를 종료하고 별도 recovery process가 exact tomb suffix를 끝내는지 및 fork→recover→wait median·p95·max를 검증한다. 실제 앱 session-host 저장소·GitHub release·credential은 건드리지 않는다).
- fresh-process current published asset-ID 재인증 집중 gate: `zig build test-session-host-release-adapter-candidate-published-cleanup-authority` (reopened aggregate와 held canonical role-A manifest에서 exact 네 local asset을 유도하고, 같은 deadline 아래 exact published release를 최초·최종 두 번 조회해 immutable lifecycle과 네 asset ID/name/size/SHA를 감싼 뒤 기존 tag-chain→release/네 asset attestation으로 sealed `VerifiedRelease`를 만든다. Debug·ReleaseFast에서 remote/local/CLI drift와 모든 실패의 publication·cleanup mutation 0을 고정하고, ReleaseFast 20회 injected aggregate source부터 재인증 reducer 전체의 median·p95·max, external-call count, failure count와 FD delta를 출력한다. actual filesystem reopen 비용과 실제 GitHub network latency나 live U5 성공을 뜻하지 않으며 앱 session-host 저장소·GitHub release·credential은 건드리지 않는다).
- stage-8 executable aggregate cleanup 집중 gate: `zig build test-session-host-release-adapter-candidate-published-cleanup-command` (token read 전 durable state를 initial/recoverable/audit로 삼분하고, recoverable intent/completion은 credential·GitHub·제품 ReopenedAggregate 없이 복구하며 initial만 current published asset을 단일 deadline으로 재인증해 crash-recoverable cleanup을 시작한다. Debug·ReleaseFast에서 closed command/outcome, exact ordering, owner/alias/cleanup과 두 fetch·attestation·cleanup의 injected timing JSON을 검증한다. harness-owned private root만 사용하므로 실제 앱 session-host 상태와 GitHub release/credential을 건드리지 않으며 실제 live 표본은 frozen signed U5 gate가 별도로 소유한다).
- stage-5/6 aggregate command closed outcome 집중 gate: `zig build test-session-host-release-adapter-candidate-aggregate-command-outcome` (`prepare-candidate-aggregate`와 `finalize-candidate-aggregate`를 `0=success|21=audit_required|22=cleanup_failed`에 결속하고 원래 오류·경로·credential이 stderr로 새지 않는지, 실패 owner의 bounded cleanup을 Debug·ReleaseFast로 검증한다. actual process 행은 filesystem 전 missing-option 실패를 byte 단위로 검사하고, 성공 process와 durable aggregate 보존은 바로 다음 aggregate-process gate가 소유한다).
- stage-5/6 aggregate reducer event 집중 gate: `zig build test-session-host-release-adapter-live-workflow-aggregate-event` (command에서 stage를 유도하고 exact exit/stderr tuple과 empty stdout만 typed reducer event로 적용하며 signal·unknown·tuple/cap drift를 보수적인 `cleanup_failed`로 닫는지 Debug·ReleaseFast로 검증한다).
- bounded dual-stream child observation 집중 gate: `zig build test-session-host-bounded-process` (기존 exit-0 capture와 함께 actual child stdout/stderr 분리 drain, nonzero·signal 관측과 플랫폼별 생성/exec 실패, 양쪽 cap+1·timeout process-group 정산, exact environment·ambient fd 차단·buffer alias·반복 FD delta 0을 Debug·ReleaseFast로 검증한다).
- stage-5/6 aggregate bounded child owner 집중 gate: `zig build test-session-host-release-adapter-live-workflow-aggregate-child` (contract argv에서 command identity를 유도하고 context+runner-authority SSOT의 closed workflow environment만 fixed storage에 복사해 actual child의 separated observation을 reducer에 적용한다. Debug·ReleaseFast에서 canonical/noncanonical tuple, timeout·cap·signal, pre-fork state/input/alias 거부, ambient secret 차단과 반복 FD delta 0을 검증하며 실제 앱 session-host 상태·GitHub release·credential을 건드리지 않는다).
- live workflow durable state handoff 집중 gate: `zig build test-session-host-release-adapter-live-workflow-state-handoff` (현재 protected run context에 digest로 결속된 pointer-free reducer state를 canonical document로 만들고, actual filesystem의 no-follow single-link `0600` leaf에서 다시 검증하며 다음 absent leaf에만 배타 게시하는지 Debug·ReleaseFast로 검증한다. 실제 앱 session-host 상태·GitHub release·credential은 건드리지 않는다).
- live workflow fixed checkpoint 및 실제 process handoff 집중 gate: `zig build test-session-host-release-adapter-live-workflow-checkpoint` (stage가 고른 아홉 fixed leaf와 canonical `maru-root-v1` private-root identity 결속, exact input→output reducer 전이와 hostile filesystem을 Debug·ReleaseFast로 검증한다) 및 `zig build test-session-host-release-adapter-live-workflow-checkpoint-process` (harness-owned 임시 root의 device/inode/uid/mode token을 고정한 뒤 init+여덟 stage를 서로 다른 실제 process로 20회 실행해 median·p95·max, PID 분리, FD delta와 residue 0을 canonical JSON으로 남긴다. 실제 앱 session-host 상태·GitHub release·credential은 건드리지 않으며 GitHub queue/network latency는 측정하지 않는다).
- live workflow checkpoint bootstrap CLI 집중 gate: `zig build test-session-host-release-workflow-bootstrap-cli` (harness-owned private `0700` root에서 current protected context의 initial leaf를 배타 게시하고 canonical initial recovery 뒤에만 `maru-root-v1` token 한 줄을 내보내는 실제 별도 process를 Debug·ReleaseFast로 검증한다. root/context/leaf drift는 output 0이며 앱 session-host 저장소·GitHub release·credential을 건드리지 않는다).
- live workflow signed candidate input 집중 gate: `zig build test-session-host-release-workflow-candidate-inputs-cli` (protected tag에서 exact candidate directory/DMG/frozen 이름을 유도하고 closed three-entry inventory의 DMG·frozen·app main을 fresh process에서 no-follow pin·재검증해 frozen↔app-main SHA를 결속한 뒤에만 `candidate_pinning` checkpoint를 전진시킨다. Debug·ReleaseFast의 성공/terminal failure, path·context·inventory·file drift, symlink·hardlink·mode·role 교환, stream 0과 actual-process median·p95·max/FD/residue diagnostic을 harness-owned private root에서 검증한다. GitHub attestation latency와 frozen signed U5 E2E는 포함하지 않는다).
- live workflow validator command bridge 집중 gate: `zig build test-session-host-release-workflow-command-cli` (기존 validator contract의 다섯 command가 stage를 직접 고르고, fresh child의 exact argv와 stage별 credential 최소 environment를 구성해 bounded exit/stderr 관측 결과를 durable checkpoint에 exact once 게시하는지 Debug·ReleaseFast에서 검증한다. unit은 다섯 outcome vocabulary와 unknown/noisy tuple의 보수적 매핑을, 기존 owner gate는 replay·skip·reverse와 root/context drift의 child 0을, bounded-process gate는 exec failure·timeout·exact environment·FD 회수를 각각 소유한다. 이 gate의 actual wrapper→synthetic-validator process chain은 harness-owned private root에서 다섯 성공 stage와 stage-3 terminal failure, stream 0, median·p95·max, 다섯 상이한 child PID, parent FD delta와 residue를 확인하며 실제 앱 session-host 상태·GitHub release·credential은 건드리지 않는다).
- live workflow 여덟 invocation composition 집중 gate: `zig build test-session-host-release-adapter-live-workflow-owner` (stage와 실행 identity를 분리 입력할 수 없는 closed union이 candidate pinning, 두 pinned action, 다섯 validator command를 exact order로 checkpoint에 결속한다. Debug·ReleaseFast에서 정상 chain, 단계별 terminal mapping, stage-3 pristine failure 전용성, replay/skip/reverse/reentry와 root/context drift의 executor 0 또는 다음 leaf publication 0을 검증하며 harness-owned private root만 사용한다).
- release validator를 실제 별도 prepare/finalize process로 실행하고 경계 시간을 재는 집중 gate: `zig build test-session-host-release-adapter-candidate-aggregate-process` (harness-owned 임시 root와 test verifier만 사용한다. baseline 5-entry/4-verifier와 upgrade 6-entry/5-verifier를 각각 prepare reap 뒤 fresh finalize PID로 실행하고, token lookup 0, profile별 fixed semantic order, destination 충돌과 finalize inventory·verifier·CLI·artifact 실패의 exact `21/audit_required`, 실패 뒤 durable-byte 정책을 검증한다. ReleaseFast는 profile별 20회 median·p95·max를 v2 진단 JSON으로 출력한다. 실제 GitHub/Apple release와 앱 session-host 상태는 건드리지 않는다).

- 영속 세션 호스트 P5c3c-3a1 TTY output/chord/deadline 집중 gate: `zig build test-session-host-3a1` (P5c3c-2b3을 상속하고 OS-neutral detach chord·stdout progress와 macOS 전용 final-address `DedicatedOutput`을 각각 Debug·ReleaseFast 3개, boundary 1개와 executable test-name sentinel로 검증한다. 전용 output은 `ttyname_r(stdout)` 경로를 `O_WRONLY|O_NOCTTY|O_CLOEXEC|O_NONBLOCK|O_NOFOLLOW`로 다시 열고 open 전후 stdout 및 새 fd의 character-device/`st_rdev`, inherited stdout status flags 불변을 확인한다. path/flags/세 fstat/open/identity 실패 주입은 publication 0과 새 fd exact close를, 실제 `openpty`는 별도 open-file-description·nonblocking·close-on-exec·stdout flags 불변·전용 fd만 close를 고정한다. 이 gate의 product caller는 exact 0이며 pre-raw owner와 raw commit은 3a2 전에는 구현됐다고 보지 않는다.)
- 영속 세션 호스트 P5c3c-3a2 pre-raw commit barrier 집중 gate: `zig build test-session-host-3a2` (3a1과 P5c3c-2b3을 상속하고 prepared TTY inspection 1개, final-address `PreRawOwner` composition 7개, imported drift regression 1개를 Debug·ReleaseFast로 실행하며 boundary 1개와 executable test-name sentinel을 고정한다. 실제 `openpty`에서 prepare 전후 termios·ANSI mutation 0, raw enter/leave exact bytes, stdin/socket/output/signal 4-entry poll set, leave 뒤 dedicated output 선-close와 5초 child deadline 안의 `TCSAFLUSH` return, byte-for-byte restore, pre-commit size drift, partial enter write rollback의 재-commit 거부, repaint allocation failure의 consumed-source/owner cleanup과 prepare/commit teardown 재진입의 typed busy 보존을 검증한다. `ExternalPumpOwner`의 retryable teardown은 busy에서 cleanup authority를 보존한다. 3b가 integrated CLI loop를 연결하기 전까지 `PreRawOwner`의 제품 caller는 exact 0이다.)
- 영속 세션 호스트 P5c3c-3b integrated external attach loop 집중 gate: `zig build test-session-host-3b` (3a2를 상속하고 final-address `IntegratedStackOwner`, 단일 제품 CLI caller와 raw/ANSI/resize/signal loop를 Debug·ReleaseFast로 검증한다. 경계 스캐너가 exact source를 읽는 상한은 저장소의 다른 제품 소스 스캐너와 같은 8 MiB이며, 이는 제품 파일 크기 제한이나 메모리 예산이 아니라 성장한 `src/main.zig`를 의미 검사 전에 잘라 내지 않기 위한 테스트 하네스 예산이다. cap을 넘는 입력은 계속 `StreamTooLong`으로 fail-close한다.)

- 파일 패널 웹 의존성 설치: `bun install --cwd web --frozen-lockfile`
- 파일 패널 zntc 번들+SRI+production third-party notice 검증: `mise run web:build`
- 파일 패널 renderer/sanitizer 테스트: `mise run web:test`
- 파일 패널 lint/format/license/전체 게이트: `mise run web:lint`, `mise run web:fmt-check`, `mise run web:licenses`, `mise run web:check` (기존 Zig `mise run check`와 분리된 opt-in 경로)
- 빌드: `mise run build`
- headless PTY 데모 실행: `mise run demo`
- app host smoke 실행: `mise run app-smoke` (`zig-out/maru-app-smoke/app-host.summary.txt`, `app-host.draw-list.txt`, `app-host.glyph-frame.txt`를 남긴다. 아직 실제 UI는 아니다)
- app frame loop smoke 실행: `mise run app-loop-smoke` (`zig-out/maru-app-loop-smoke/app-loop.summary.txt`, `app-loop.frames.txt`, `app-loop.screen.txt`를 남긴다. 실제 AppKit event loop는 아니지만, output frame, idle frame, termination frame을 반복 tick으로 만들 수 있는지 검증한다)
- live PTY app frame loop smoke 실행: `mise run app-pty-loop-smoke` (`zig-out/maru-app-pty-loop-smoke/app-pty-loop.summary.txt`, `app-pty-loop.frames.txt`, `app-pty-loop.raw.txt`, `app-pty-loop.screen.txt`, `app-pty-loop.snapshot.txt`를 남긴다. 실제 PTY reader thread와 반복 `FrameLoop`를 함께 검증하지만 아직 실제 UI는 아니다. PTY event drain은 기본 5000ms deadline을 갖고, summary에 `drain_timeout_ms`를 남긴다)
- interactive shell app frame loop smoke 실행: `mise run app-pty-interactive-loop-smoke` (`zig-out/maru-app-pty-interactive-loop-smoke/app-pty-loop.summary.txt`, `app-pty-loop.frames.txt`, `app-pty-loop.raw.txt`, `app-pty-loop.screen.txt`, `app-pty-loop.snapshot.txt`를 남긴다. `$MARU_INTERACTIVE_SHELL` 또는 `$SHELL -i`를 실행하고, `FrameLoop.handleKeyEvent -> KeyBindingResolver -> SurfaceRuntime.writeInput` 경계로 marker command를 보내 반복 frame artifact까지 확인한다. 사용자 dotfile/prompt escape 영향을 받으므로 기본 `check`에는 넣지 않는다. PTY event drain은 기본 5000ms deadline을 갖고, summary에 `drain_timeout_ms`를 남긴다)
- live PTY app host smoke 실행: `mise run app-pty-smoke` (`zig-out/maru-app-pty-smoke/app-pty.summary.txt`, `app-pty.raw.txt`, `app-pty.screen.txt`, `app-pty.snapshot.txt`, `app-pty.frame.txt`를 남긴다. 실제 PTY output이 app host renderer frame까지 들어가는지 검증하지만 아직 실제 UI는 아니다. PTY event drain은 기본 5000ms deadline을 갖고, summary에 `drain_timeout_ms`를 남긴다)
- **프레임 타이밍 진단**(`MARU_DEBUG=1`): `logFrameTime`이 tick을 단계 트리로 분해해 `<cache>/maru/app.log`에 남긴다 —
  느린 tick(총>8ms)은 즉시 `SLOW` 한 줄, 약 1초 창마다 실효 rate·mean/max·단계 비중. 단계 트리와 읽는 법은
  [present cadence §10.6](io-render-present.md)이 단일 출처다. GUI로 띄우면 stderr가 `/dev/null`이라 앱이 스스로
  app.log로 돌린다. 터미널에서 잴 때는 **stderr를 파일로 리다이렉트**하면 **그 파일**에 쌓인다(앱은 `/dev/null`
  stderr 만 app.log 로 돌린다 — 2026-10-02 전에는 「tty 가 아니면」이라 이 경우에도 app.log 로 갔다):
  `MARU_DEBUG=1 ./zig-out/Maru.app/Contents/MacOS/maru-macos-app > /tmp/maru.out 2>&1`
  - ⚠️ **성능을 잴 때는 반드시 `-Doptimize=`를 준다.** `zig build macos-app`은 `standardOptimizeOption` 기본이라
    **Debug**이고, 이미지 경로 실측에서 ReleaseFast보다 **15배** 느렸다(§10.6 표).
  - 진단 전용 env: `MARU_FT_WINDOW_SIZE=WxH`(초기 창 크기 pt). 기본 960×600에서는 큰 창에서만 드러나는
    프레임 비용이 **재현되지 않는다** — 실환경 크기를 줘야 한다. (줄끝 trim·이미지 버퍼 재사용은 2026-09-14
    제품 동작으로 승격돼 스위치가 없다 — §10.6.)
  - **락 경합 두 방향**: SLOW 줄 아래 `└ lockCore 대기 합/최대/횟수`(메인이 코어 락을 기다린 시간)와
    `└ 리더 core.write 보유 합/최대/청크 | 리더 락대기`(I/O 스레드가 쥔·기다린 시간)가 따로 찍힌다. **보유가
    짧은데 대기가 길면** 잠금 길이가 아니라 차례(불공정 락 기아) 문제다 — 청크를 더 쪼개지 말 것.
    `└ kitty transmit(락 아래) 합 = base64 + inflate + store + display`는 이미지 마지막 청크가 락 아래에서
    쓴 시간(§13.7 — 보유가 긴 쪽). 셋 다 SLOW 와 무관하게 1ms 를 넘으면 찍힌다. 1초 요약 끝의 `img=장수/MB`
    는 그 창에 GPU 로 올린 이미지(§13.8) — SLOW 가 0 이라도 이미지가 실제로 흐르는지 보는 양성 신호다.
    1초 창마다 `lock sites:` 줄과 상위 12 지점(`0x오프셋 tick|밖 ×횟수 보유 합/최대`)이 붙는다 — 메인이 코어 락을
    **어디서 몇 번** 잡는지의 인벤토리(§12.9). 오프셋은 `lockCore` 기준이라 `dsymutil -o x.dSYM <bin>` 뒤
    `atos -o x.dSYM/Contents/Resources/DWARF/<bin> -l 0x100000000 $((lockCore 링크 주소 + 오프셋))` 로 줄 번호까지 푼다.
    SLOW 줄의 `횟수=` 는 tick 시작에 0 이 되므로 tick 사이의 호스트 ABI 폴 2회를 **뺀** 값이다.
    `└ grid=` 줄과 1초 창 `shape:` 줄은 활성 grid shaping 의 단계(native[폰트/조립/CTLine/방출]·records·build)와 run
    반복률 시뮬레이션(직전/최근64 프레임) — run 캐시가 그 워크로드에서 얼마나 적중할지의 추정([present cadence §10.7](io-render-present.md)).
    같은 줄 끝의 `캐시 적중 h/n 항목 e KB` 는 실제 run 캐시(§10.8)의 창 델타와 상주 크기다.
  - 진단 전용 env: `MARU_FT_SPLIT=N` — 열두 번째 tick 에 활성 pane 을 N 개로 가로 split 한다(각 pane 이 같은
    `MARU_INTERACTIVE_SHELL` 페이로드를 돈다). 멀티 pane 이 tick 예산에 미치는 영향을 재현한다(§10.7·§10.8 실측).
    읽는 법과 실측은 [Phase 2~4 계획 §13](plans/io-render-threading.md).
- macOS visible window smoke 실행: `mise run macos-window-smoke` (창이 너무 빨리 닫히면 `MARU_WINDOW_SMOKE_MS`로 노출 시간을 ms 단위로 늘려 수동 확인한다. 기본 1500ms, 상한 600000ms)
- macOS window smoke 계약 테스트: `mise run test-macos-window-smoke`
- macOS Metal 제품 atlas shader sampling smoke 실행: `mise run macos-metal-smoke` (창이 너무 빨리 닫히면 `MARU_METAL_SMOKE_MS`로 노출 시간을 ms 단위로 늘려 수동 확인한다. 기본 1500ms, 상한 600000ms)
- macOS Metal smoke 계약 테스트: `mise run test-macos-metal-smoke`
- macOS Chrome Lab Metal readback smoke 실행: `mise run macos-chrome-lab-smoke` (`empty`·`loading`·`retained-list`을 각각 test-only process로 실행해 `zig-out/maru-macos-chrome-lab/<scenario>.{ppm,png,json}`을 남긴다. 제품 `maru_metal_renderer_draw`의 오프스크린 readback을 쓰며, `text_rasterized=false`인 현재 slice는 rounded card/shadow·geometry만 검증한다)
- macOS Chrome Lab readback 계약 테스트: `mise run test-macos-chrome-lab-smoke`
- 도크 시각 골든: **`mise run macos-dock-visual-golden` 한 줄로 돌린다**(캡처를 다시 만든 다음 비교한다).
  `zig build test-dock-visual-golden`만 따로 돌리면 **디스크에 남아 있는 옛 캡처와 비교돼 조용히 통과한다** —
  코드를 고치기 **전에** 스모크를 돌려 뒀다면 그 캡처가 곧 옛것이다(2026-08-19에 그렇게 통과시켰다가 CI가
  `scm-list-rows`에서 잡았다. 그전에 편집기 세션도 같은 함정에 한 번 걸렸다). 골든을 갱신할 때는
  `MARU_UPDATE_GOLDEN=1 zig build test-dock-visual-golden`으로 다시 만들고 **눈으로 확인한 뒤** 커밋한다.
- 헤더 hover 판 시각 골든: **`mise run macos-header-hover-visual-golden` 한 줄로 돌린다**(실제 앱으로 1x·2x 를 찍은 다음
  비교한다). 사이드바 헤더(◧·⚙·+·종)·접힌 ◧·도크 토글의 hover 판을 본다 — Chrome Lab 은 app_session 을 타지 않아 판의
  자리 계산을 못 보므로 캡처는 `tools/header-hover/capture.sh` 가 실제 앱으로 만든다. `zig build test-header-hover-visual-golden`
  만 따로 돌리면 옛 캡처와 비교되거나(낡은 캡처는 실패로 거부한다) 캡처가 없을 때 건너뛴다. 갱신은 `MARU_UPDATE_GOLDEN=1` 이고
  [무엇이 찍혀 있어야 하는지](../tests/fixtures/golden/header-hover/README.md)와 대조해 **눈으로 확인**한 뒤 커밋한다.
- macOS live PTY Metal smoke 실행: `mise run macos-app-pty-metal-smoke` (controlled PTY command output과 AppKit synthetic `keyDown:`에서 얻은 key event가 app host keybinding resolver를 통과하는 roundtrip을 실제 AppKit/CAMetalLayer 창의 CoreText glyph atlas shader sampling까지 태우고 `zig-out/maru-macos-app-pty-metal-smoke/app-pty-metal-frame.ppm` screenshot artifact를 남긴다. 마지막 visible frame 뒤에는 같은 Metal terminal window의 AppKit close delegate가 Zig callback을 통해 `FrameLoop.closeActiveLivePty -> LivePtyRegistry.closeActive -> LivePtySession.closeAndDetach` 경로를 호출하고, `terminal_close_*`, window close, registry mapping 제거 gate도 summary에 남긴다. PTY ready marker와 종료 drain은 기본 5000ms deadline을 갖고, summary에 `drain_timeout_ms`를 남긴다. 창이 너무 빨리 닫히면 `MARU_APP_PTY_METAL_SMOKE_MS`로 조절한다. 이 controlled smoke 자체는 실제 shell startup이나 제품 tab/window close button 검증이 아니다)
- macOS interactive shell live PTY Metal smoke 실행: `mise run macos-app-pty-interactive-metal-smoke` (`$MARU_INTERACTIVE_SHELL` 또는 `$SHELL -i`를 실제 AppKit/CAMetalLayer 창 경로에 태우고, AppKit synthetic `Cmd+B`에서 얻은 key event가 app host keybinding resolver를 통과해 marker command와 `exit`를 shell에 보내는지 확인한다. `zig-out/maru-macos-app-pty-interactive-metal-smoke/` 아래 raw/screen/snapshot/screenshot artifact를 남긴다. prompt/dotfile 영향을 받는 실제 shell을 visible renderer에 연결하지만, 아직 사용자가 계속 타이핑하는 제품 event loop는 아니다)
- macOS live PTY Metal manual keyDown smoke 실행: `MARU_APP_PTY_METAL_KEYDOWN_SOURCE=manual MARU_APP_PTY_METAL_KEYDOWN_MS=15000 mise run macos-app-pty-metal-smoke` (Metal terminal window가 뜨면 사용자가 `Cmd+B`를 직접 누른다. 이 경로는 물리 키보드 -> 같은 Metal terminal window의 AppKit `keyDown:` -> Zig `terminal.KeyEvent` -> app host resolver -> PTY write -> Metal screenshot까지 확인하지만, 여전히 한 번의 smoke이고 지속 실행되는 제품 shell loop는 아니다)
- macOS live PTY Metal smoke 계약 테스트: `mise run test-macos-app-pty-metal-smoke`
- 캡처 오류 진단 회귀: `sh tools/test-macos-capture-diagnostics.sh`는 실제 공유 PPM writer의 RGB·stride와 open/header/pixels/close 실패를 검사한다.
- 알림 클릭·상태 분리: `zig build test-notification-click-state` (15개. 발신 surface, 창·pane 이동·닫힌 대상, 훅/OSC 중복 억제, pane별 상태·알림과 backlog를 검증). `zig build test-notification-local-route` (22개. 실행별 epoch·숫자 파싱과 창 이동·원래 창 종료 뒤 현재 소유자 라우팅을 검증).
- 커서·탭 전환 PTY 정착 회귀: `zig build test-cursor-pty-settlement` (12개. 실제 자식의 시작 문구와 줄바꿈을 기다리고, 지연된 시작 출력·백그라운드 에코 중 커서 위상·sync 전환·셀 픽셀 전송을 검사한다.)
- macOS Swift/Zig app host ABI 계약 테스트: `mise run test-macos-app-host-abi` (Swift 제품 app host가 호출할 C ABI version, ownership capability, key/resize DTO layout을 Zig와 C header 양쪽에서 검증한다. aggregate에서는 process-global signal/seal/daemon namespace와 CoreText cache 행을 제외하고, 같은 명령이 실제 TTY exact 8 → external attach exact 1 → attach resolver exact 1 → generation event release exact 5 → CoreText import sentinel+cache reuse/eviction exact 2를 fresh process로 직렬 실행한다. CR6a-2 real-host launch 행은 `zig build test-session-host-cr6a2` 전용 artifact가 소유한다.)
- provider session continuity 제거 gate: `mise run test-provider-session-removal` (42개, macOS 제품 AppSession 경로에서 provider config/mapping 무변경, **상태줄 훅 제거**(감쌌던 원본 복원·우리 파일 회수·남의 `statusLine`은 그대로), provider 훅 설치·제거와 codex 신뢰 기록, 최초 에이전트 감지·종류 변경·종료 시 사이드바 행 재투영, **Codex 질문 훅의 입력 대기·답변·취소 배지 전이와 C1/C2 가드와 완료 알림 1.5초 유예·재개 취소·턴당 1회·pane별 발송**, legacy 2-window parse/apply/write-new, interactive login-shell 복원 요청, ABI window count/active/apply를 무인 검증한다)
- 영속 세션 호스트 codec/서버 테스트: `zig build test-session-host` (persistent-session P3/P5 — MRSH 32-byte header/major 검증, partial I/O frame parser, kind별 payload cap·`maru.screen-stream.v1` snapshot/delta codec, `TerminalRuntimeRegistry` controller/observer와 prepared takeover/release state machine, 서로 다른 fd의 같은 local stream 1을 global subscription으로 구분하는 generation-CAS `controller.status/takeover/release` 및 revocation/response atomic control batch, old/new input 권위 전환·release·EOF/ABA/upgrade drain, exact-stream notification auth와 response-admission 뒤 generation-CAS consume, strict `runtime.spawn_full` dispatch, 실 unix socket/독립 `maru-sessiond` process smoke와 실제 빌드된 `maru __session-host <socket>` 제품 launch argv→hello→`host.info` 왕복, U0 inventory와 U1~U5 component seam을 검증한다. 이 명령의 green만으로 frozen release provenance·제품 rollback·multi-runtime exact reattach·앱 재실행을 포함한 U5 release gate 완료를 주장하지 않는다. 제품 launch smoke는 전용 test marker가 있으면 필수이며 artifact wiring이 빠져도 skip하지 않는다. 실 socket/fork/제품 exec는 macOS opt-in이며 기본 `test`에도 편입)
- U1 handoff stable-field exhaustive equality 집중 gate: `zig build test-session-host-handoff-exhaustive` (`core_fields_v1` 자체를 coverage SSOT로 순회해 유효한 fixture 집합이 모든 tag를 적어도 한 번 기본값과 다른 canonical field bytes로 만드는지와 각 `encode → decode → encode` 전체 envelope exact equality를 Debug·ReleaseFast에서 검증한다. 상호배타 parser continuation은 별도 fixture로 나누고 raw struct의 도달 불가능 조합으로 coverage를 채우지 않는다.)
- 영속 세션 호스트 F3b 집중 gate: `zig build test-session-host-f3b` (compile-time `f3b` filter와 실제 Darwin socketpair→public `pumpRxTurn` cleanup replay sentinel을 사용해 revoke·whole-turn integration 회귀만 빠르게 실행한다. 이 focused gate만으로 F3 전체 완료를 주장하지 않는다. `zig build test-session-host -- --test-filter f3b`는 Zig compile-time test filter가 아니며 테스트 0개 성공을 오인할 수 있으므로 증거로 사용하지 않는다)
- 영속 세션 호스트 F3c0 집중 gate: `zig build test-session-host-f3c0` (`control_response_wire` request/response codec, `RemoteRuntime` request/decode parity, external pump typed admission·allocation fail-index·expectation tamper를 각각 compile-time `typed control admission` filter로 실행하고 component별 executable sentinel이 zero-test green을 막는다. permit 발급·semantic success·recovery mutation은 의도적으로 포함하지 않으므로 이 gate만으로 F3c나 2b2 완료를 주장하지 않는다)
- 영속 세션 호스트 F3c1 집중 gate: `zig build test-session-host-f3c1` (exact completed-owner 예외를 가진 clean drain evidence, final-address permit/verdict preparation, immutable terminal evidence→binding/take/frozen destination seal과 private publish-before-free exact cleanup을 compile-time `completed drain` filter 및 executable sentinel로 검증한다. typed-success semantic consume·recovery mutation·제품 pump 호출은 후속 f3c2/2b2e-integration/f3d 범위이므로 이 gate만으로 F3c나 2b2 완료를 주장하지 않는다)
- 영속 세션 호스트 recovery contract 집중 gate: `zig build test-session-host-recovery-contract` (control request의 pre-token `RecoveryControlAuthority`, ACK 뒤 barrier-only `awaiting_snapshot`, barrier 이후 snapshot candidate DTO의 origin/epoch/range/nonzero committed-generation을 검사하는 pure `snapshot_in_flight` binding plan을 component filter와 executable sentinel로 검증한다. completed-aware whole-drain permit 발급은 f3c1-base가 소유하며, 실제 ledger commit receipt·storage seal·product callsite와 same-lease semantic commit은 후속 2b2e-integration/f3c2/f3d 범위다)
- 영속 세션 호스트 2b2e integration 집중 gate: `zig build test-session-host-2b2e-integration` (기존 recovery reducer의 exact `resync_ack` ACK transaction과 별도 snapshot transaction을 검증한다. snapshot source는 `commit_pending|already_committed` closed union이며 ledger actual-token final-address output·one-shot claim, first-exact bind/나머지 cleanup, barrier 전·걸침·후 disposition, committed binding의 awaiting/ledger/source/ACK provenance, copy·cross-storage·cross-lease·claim-owner·slot-generation ABA·replay/tamper, callback storage descriptor bounded-quarantine와 teardown final-zero를 component filter 및 executable sentinel로 고정한다. 이 gate는 private 2b2e consumer seam의 완료 증거이며 completed payload callback tail, bounded post-response side-intent 배열, 실제 ACK→side-intent→binding 제품 orchestration은 후속 f3c2/f3d 범위다.)
- 영속 세션 호스트 F3c2 집중 gate: `zig build test-session-host-f3c2` (final-address tagged semantic take가 resize/resync branch, ACK 전 projected-state side-intent preflight, actual-token binding, callback-free publication과 publish-before-free cleanup을 all-or-none으로 닫는지 검증한다. executable sentinel이 exact named behavior, 네 private entrypoint의 제품 callsite 0, first-write 이후 projected/retained aggregate/combined intent cleanup의 raw lookup·validator·fallible operation 0을 고정한다. Debug/ReleaseFast에서 changed true/false와 generation order/equivocation, candidate 0/1/64, copy/move/cross-owner/splice/replay, 실제 duplicate response의 protocol-terminal+final-zero, 실제 max request-ID 성공 뒤 peer/TX/correlation mutation 0 exhaustion, callback reentry와 payload·allocator `0x1` drift를 검증한다. 실제 `pumpRxTurn` branch 선택과 side-intent 제품 생산은 f3d 범위다.)
- 영속 세션 호스트 F3d 집중 gate: `zig build test-session-host-f3d` (기존 `pumpRxTurn`의 held whole-turn lease 안에서 completed-control evidence를 exact once resize/resync/terminal semantic consumer로 연결한다. resize는 canonical full-state를 게시하고, resync ACK는 `awaiting_snapshot` barrier를 게시하며, malformed response는 기존 terminal binding/cleanup으로 수렴한다. executable sentinel은 제품 orchestration callsite exact 1과 해당 구간의 새 clock/allocator/socket/lease 0을 고정하고, filtered tests는 세 제품 경로, response cleanup callback의 owner drift→invariant terminal+quarantine, authenticated destroyed-intent tombstone의 exact reset 및 forged field/digest/address 거부를 Debug/ReleaseFast로 검증한다. hostile socket 순열·allocation fail-index·stress는 f3e 범위이므로 이 gate만으로 F3나 2b2 완료를 주장하지 않는다.)
- 영속 세션 호스트 F3e 집중 gate: `zig build test-session-host-f3e` (pure 전수표 1개와 제품 5개를 exact-count한다. response↔revoke/HUP·control `none|queued|partial|fully_sent|response_wait|missing|invalid`·deadline 경계를 먼저 닫고, injected revoke 1/64/65·parser resident 65·readable+writable write 0·EINTR/EAGAIN·input/control offset 0/partial·input retired/control response-wait, 실제 Darwin socketpair의 response/FIN·partial frame·drip 순열, allocation fail-index와 bounded stress의 common TX/parser/ledger/completed/FD final-zero를 검증한다. 실제 socketpair가 skip되는 플랫폼이나 0-test filter는 완료 증거가 아니며, 이 gate만으로 stable owner binding 2b3을 주장하지 않는다.)
- 영속 세션 호스트 P5c3c-2b3 집중 gate: `zig build test-session-host-2b3`과 `zig build -Doptimize=ReleaseFast test-session-host-2b3` (최종 주소 owner 이동 거부, `Prepared` 일회성 consume과 stable adapter bind, adoption allocation callback의 source prebind TOCTOU typed reject, attachment-held charged lease의 storage teardown 차단, connection-fatal latch 뒤 attachment-first release→storage teardown, 실제 `external_attach.prepare`→one pump/control/teardown, parser partial·request ID·capability byte-exact 보존, owner init 전체 allocation fail-index의 source-or-owner exact cleanup, 실제 socket revoke와 control absolute timeout fail-close, attachment queue append·screen apply OOM의 stable charged release를 9개로 exact-count하고 executable sentinel로 0-test 통과를 막는다.)
- 영속 세션 호스트 2c3c C1 집중 gate: `zig build test-session-host-2c3c-c1` (raw extern `RuntimeControl`과 nested core-command tag의 0...255 raw-first decode, exact `ControlError`/facade signature, canonical capability·stream injection, 모든 core-command 최대 payload의 bounded encoder 적합성, dedicated scroll/core wire kind, lifecycle·role·thread·fork·stale·revoke authority와 allocator callback reentry permit, C1 product-callsite 0을 Debug·ReleaseFast runtime 7+boundary 1 exact-count로 검증한다. queue 배선 완료 증거는 C2/C3 gate가 소유한다.)
- 영속 세션 호스트 2c3d C1 집중 gate: `zig build test-session-host-2c3d-c1` (accepted/unknown admission·allocator seal, byte-canonical opaque `EventOwner`, binding별 monotonic generation과 same-address ABA, `.event` short permit, ordinary/idle/`ended_pending` take 및 제품 callsite 0을 Debug·ReleaseFast runtime 22+boundary 1 exact-count로 검증한다. 임시 allocator scope 전후의 sibling batch/ended 정합과 publication OOM도 검사한다. release·quarantine은 C2, 제품 drain·actual socket은 C3 gate가 소유한다.)
- 영속 세션 호스트 2c3d C2 집중 gate: `zig build test-session-host-2c3d-c2` (public `releaseEvent`, cleanup pin, post-poison exact free, callback all-mutex release/reentry closure, 4,096-slot·1 GiB trusted quarantine와 corrupt handoff를 C2-exclusive runtime+boundary exact-count로 검증한다. 제품 `GenerationAttachment` drain·actual socket·source-zero는 C3 gate가 소유한다.)
- 영속 세션 호스트 2c3d C3-1 집중 gate: `zig build test-session-host-2c3d-c3-1` (`GenerationAttachment` inline owner·비권위 generation mirror·construction reserve와 teardown `Busy -> explicit release -> success`, zero/nonzero mirror drift의 canonical cleanup 우선, copy/foreign-thread mutation 0, release callback 재진입 Busy, stream-operation identity 소진의 trusted no-free 수렴, reserve 실패 rollback, same-address ABA current no-free handoff 및 owner-range/2 MiB aggregate budget을 Debug·ReleaseFast runtime 7+boundary 1 exact-count로 검증한다. 제품 purge-first drain은 C3-2, actual socket/source-zero는 C3-3이 소유한다.)
- 영속 세션 호스트 2c3d C3-2 집중 gate: `zig build test-session-host-2c3d-c3-2` (C3-1 전체를 상속하고 무인자 generation ended purge facade, release-pending→purge-first 제품 drain, `.ended_pending` exact budget 재시도, ended 우선 short-circuit, ordinary resized 결과와 injected failed outcome의 settlement 전 보존, deterministic release-result Busy seam의 다음-tick exact-owner 재시도, sibling/legacy 보존 및 generation→legacy fallback 0을 Debug·ReleaseFast attachment runtime 8+actual generation `RemoteRuntime` product drain 1+boundary 1 exact-count로 검증한다. 이 fault seam은 실제 다중 consumer E2E가 아니며 actual socket event의 revoked→fence→release와 generation raw Client event source-zero는 C3-3이 소유한다.)
- 영속 세션 호스트 2c3d C3-3 confirmed poison 집중 gate: `zig build test-session-host-2c3d-c3-3` (C3-2 전체를 상속하고 registered ClientSlot/node owner-thread admission, blocking deferred fd-open 수렴, external typed invalid/canonical teardown Busy의 durable mutation 0, partial pending exact free 1, allocator callback poison/input/control 재진입 Busy, first-reason 보존, `fd == -1`, peer EOF와 idempotency를 Debug·ReleaseFast runtime 1+boundary 1 exact-count로 검증한다. 기존 `EventAuthority` revoke class/derived aggregate·제품 failure settlement/source-zero·revoked actual-socket roundtrip은 후속 C3-3 slice다.)
- 영속 세션 호스트 2c3d C3-3a1 dormant authority 집중 gate: `zig build test-session-host-2c3d-c3-3a1` (C3-3 gate를 상속하고 기존 `AttachmentCleanupRegistry.EventAuthority`의 accepted-revoke class와 checked derived cache를 Debug·ReleaseFast registry runtime 7+boundary 1로 검증한다. ordinary/unknown class none, reserved/live/releasing, 정상·corrupt final consume, sibling `0→1→2→1→0`, pre-reserve `0→0`, post-reserve abort `0→1→0`, copied registry 거부, same-address generation ABA, typed stale/double settlement delta 0과 test-only bounded scan/cache 일치를 고정한다. production은 affected row+checked counter O(1) 검증만 하며 이 standalone gate가 고정한 product take/query caller는 활성화 전 exact 0이다. no-fail continuation/recovery replay·unauthorized underflow subprocess는 C3-3a3가 소유하고, 이 dormant gate의 green은 C3-3a2 final-admission이나 C3-3a3 제품 활성화를 뜻하지 않는다.)
- 영속 세션 호스트 2c3d C3-3a2 dormant final-admission 집중 gate: `zig build test-session-host-2c3d-c3-3a2` (C3-3a1을 상속하고 final-address owner/copy/replay·active tamper fail-stop, clear admit+teardown fence, queued blocker, injected aggregate+sibling projection, callback/foreign/active-permit·execution-lease contention을 Debug·ReleaseFast transaction runtime 7+current-family regression 5+boundary 1로 검증한다. current family는 blocking/nonblocking input, generation control, pending output, 모든 raw `callOrdered` RPC와 nonblocking/RPC resync 두 경로다. transport는 typed `Busy`, RemoteRuntime nonblocking/pending/resync stream은 progress `false`, raw RPC는 `AdminBusy`, observer resize는 success no-op와 exact owner retention을 유지한다. owner-query destination이 slot/node/operation registry/request owner/binding storage와 겹치거나 held-operation destination이 operation exact extent 또는 최대 4개의 추가 caller protected range와 겹치거나 range가 overflow/cap 초과이면 execution lease 전에 `InvalidOwner`다. active raw lifecycle/ownership tag는 `u8`로 선검증하고 self/ownership/content drift는 fail-stop하며 두 ownership mode의 foreign settlement는 mutation 0 `InvalidOwner`다. attach prepared request/execute는 기존 fence 회귀만 상속하고 future 2c3e typed execute는 signature type assertion·caller 0이다. 새 mutex/fence/generation 없이 기존 registered operation의 shared pin을 existing execution lease로 upgrade하고 held internal leaf 뒤 downgrade한다. already-operation wrapper의 caller는 a2 test harness뿐이다. a1 query와 a2 transaction은 각각 declaration exact 1·production caller exact 0이고 실제 연결은 a3가 소유한다.)
- 영속 세션 호스트 2c3d C3-3a3 revoke ordering activation 집중 gate(구현·활성화 완료): `zig build test-session-host-2c3d-c3-3a3` (C3-3a2를 상속하고 a1 take/release와 a2 final admission을 동시에 활성화한다. Debug·ReleaseFast product runtime 10+actual-socket 2+boundary 1로 permit→public prepare→registered operation→direct lease→held validate/borrow 뒤 각 take precommit fault와 ClientSlot-only held commit wrapper의 `Terminal|Corrupt|InvalidPrepared`와 reserve 전 direct-lease `Busy`가 public prepared abort/reset→operation release→permit abort를 거쳐 `(queue=1,prepared=pristine,aggregate=0,permit/pin/quarantine/reserved-authority=0)`으로 수렴하는지, queue commit 뒤 a1 publish→permit no-fail consume→lease downgrade→transaction consume→operation release final stage를 고정한다. private live-operation mint receipt의 SSOT는 4,096-slot process-global bounded registry이며 mutex 아래 O(1) free-stack/direct-slot을 쓴다. atomic registry token은 pre-lock locator만 소유하고 tuple/live는 mutex 안에서 slot index+generation+registry key+final address+Client/operation+PID/process nonce+thread exact key로 consume/abort한다. canonical `errdefer`가 capacity를 회수하며 deterministic consume-vs-abort는 winner 하나만 slot을 반환한다. PID/process nonce/TLS precheck와 lock 뒤 PID 재검증은 fork child를 상속 mutex/Client 접근 전 거부한다. held API는 raw pointer/public digest/local pin을 금지하고 opaque handle `{slot index,slot generation,private key,publication identity,operation identity}`만 받는다. receipt registry와 별도인 process-private bounded 4,096-slot keyed capability registry가 O(1) free-stack/direct-slot으로 active/closing/readers를 소유한다. 별도 bounded 4,096-slot O(1) reader-pin registry는 final pin address+reader slot/generation/key+capability slot/generation/key canonical row를 먼저 등록한 뒤 readers를 올리고, exact one-shot row consume만 unpin/close owner reader를 내린다. copied/moved/forged/double-unpin/sibling pin은 mutation 0이다. settlement pre-lock은 registry PID/nonce+reader-slot bounds만 읽고 public `pin.fields` authority는 0이다. mutex 안 final-address/reader slot-gen-key row exact consume→canonical cap slot-gen-key materialize→owner process/thread/TLS compare 뒤에만 readers--하며 close drain은 captured canonical cap tuple만 쓴다. OOB/foreign/fork fields tamper는 mutation 0이고 injected reader-capacity exhaustion seam은 out pristine/readers unchanged와 즉시 reuse를 검증한다. capability key는 module-private 256-bit production random secret의 keyed BLAKE3 transcript를 64-bit로 축약한 probabilistic private discriminator다. immediate reuse의 exact ABA authority는 slot generation이며 old/new key inequality 테스트는 관측 oracle이지 absolute collision-free 계약이 아니다. registry pin 뒤에만 private guard에 capability pointer/fence/body를 materialize한다. publish exhaustion은 pristine rollback한다. end는 active→closing→self reader release→readers 0→generation bump/free-slot 뒤 body lifetime을 끝낸다. closing 게시 직후 late pin reject+close wait, same-address immediate reuse, mmap-unmap stale, forged key/fork/replay와 caller/private-registry closure를 고정한다. fault/closing hook은 `builtin.is_test` conditional private storage/API라 설계상 production callable API가 없으며 nm/symbol-zero 검증은 주장하지 않는다. max-terminal issuer와 forged/copied/foreign/callback/publication-teardown/fork PoC, deterministic end-vs-reader·consume-vs-abort, abort-capacity 원복·O(1) free-count oracle의 typed reject·mutation 0을 고정한다. Zig build에 TSAN target은 없으며 Debug·ReleaseFast deterministic interleaving과 atomic ordering review가 검증 경계다. activation 중 callback reentry·foreign·teardown 거부와 persistent-session-host.md closed 7-row의 facade blocker 결과·owner 보존을 검증한다. boundary는 held wrapper의 ClientSlot-only exact activated caller inventory와 `idle|ended_pending`의 transaction/operation/lease/quarantine/pin/a1 0, `idle=(prepared pristine, permit consumed)`, `ended_pending=(prepared tombstoned, permit consumed)`을 고정한다. check 뒤 aggregate race에서도 public nonblocking input은 `0`, public control은 성공 반환+FIFO 유지, internal pump는 progress `false`다. target pending outbound offset 0은 exact free 1/wire 0, partial은 no-retry fail-close, sibling은 offset/owner 보존·flush 0 뒤 aggregate zero에서 재개한다. C3-3b failure settlement와 C3-3c actual socket/source-zero는 후속이다.)
- 영속 세션 호스트 2c3c C2 집중 gate: `zig build test-session-host-2c3c-c2` (C1 runtime 7+boundary 1에 더해 generation nonblocking adapter의 closed command projection, exact 오류 정규화, 실제 generation attach의 supported/unsupported wire 0, canonical frame-allocation OOM retain·무독성·exact-once retry, 포화 socket의 zero/partial/full pending 진행, pending input→core→coalesced scroll→input suffix 순서, peer close의 hard-error queue retain, queue 64/65 및 allocation fail-close를 Debug·ReleaseFast runtime 5로 검증한다.)
- 영속 세션 호스트 2c3c C3 집중 gate: `zig build test-session-host-2c3c-c3` (C2 전체 인벤토리에 더해 blocking generation RemoteRuntime 5+slice-exclusive Client write 1을 Debug·ReleaseFast로 실행한다. 실제 generation attach의 input→control→input 순서, Unsupported wire 0, input/control OOM queue 폐기 후 각각의 실제 terminate RPC, OOM queue retain·exact-once retry, active drain 재진입 AdminBusy/논블로킹 pump 보류와 queue 단일 소비, detach fail-close/RPC 0, 새 scroll/core frame의 injected 0·1·len-1·plain full/EINTR write suffix offset과 ambiguous partial fail-close를 검증하고 boundary 1로 generation direct Client/RPC fallback 0과 legacy/resync baseline을 고정한다.)
- 영속 세션 호스트 실제 PTY/RSS gate(macOS): `zig build test-session-host-slow-observer-macos` (driver와 fixture host를 ReleaseFast로 빌드해 별도 host PID의 제품 RuntimeManager/SocketServer/poll-owner loop, wire runtime.spawn의 실제 forkpty, controller/slow/healthy 세 connection, 실제 slow write stall 뒤 controller token→healthy screen 진행, `proc_pid_rusage:RUSAGE_INFO_V4` raw sample과 logical ledger/cleanup을 `tests/artifacts/perf/session-host-slow-observer-macos.json`에 남기고 exact-schema validator로 판정한다. test runner RSS·`ru_maxrss`는 쓰지 않는다)
- 영속 세션 호스트 P5b2b3 같은-connection partial-batch 집중 gate: `zig build test-session-host-p5b2b3` (Debug·ReleaseFast에서 실제 `connection_turn.Client` 및 `SocketServer`+`poll_owner.Owner`에 두 runtime stream을 붙인다. 같은 GUI socket의 initial attach가 16 MiB 상한을 넘으면 그 요청만 `payload_too_large`이고 기존 sibling tracker·connection·후속 ping이 생존하는지 먼저 고정한다. 이어 tiny socket buffer의 kernel short write와 후속 stall, target batch 종단까지 drain, sibling frame, invalidation exact 1, resync ACK→fresh snapshot→`valid`, 후속 `host.info`와 teardown ledger 0을 검증한다. 제품 `Client`/`ScreenInbox`의 완성 target 뒤 target-only invalidation과 sibling 보존, 종단 없는 partial queue의 fail-close도 같은 gate가 고정한다.)
- CR6f/P4 E3a 실제 PTY output-wake·screen-idle gate(macOS): `mise run session-host-cr6f-output-wake` (위 slow-observer 제품 fixture를 ReleaseFast로 새로 실행해 실제 `/bin/cat` runtime 1·10·100개에 각각 controller+observer를 붙이고 1초 steady idle마다 screen snapshot/delta call, screen-owned allocation, core-lock acquisition 증분 exact 0과 host user+system CPU 100ms 이하를 고정한다. 100개가 안정 상태가 되면 phase barrier가 과거 telemetry peak를 현재값으로 초기화하고 새 GUI connection 하나가 observer로 1→100 순차 재attach한다. schema v6 artifact에는 각 attach+initial snapshot 원시 지연·snapshot byte·RSS, 격리된 ledger queue/base/control/total peak와 각 한도, 계측 RPC를 제외한 1/10/50/100 누적 지연을 남긴다. 1-runtime 행은 output-wake notify/write/coalesce/drain 증가 0과 더 강한 CPU 25ms 상한도 함께 지킨다. 이어 controller marker 40개의 healthy observer raw monotonic latency와 실제 notifier/write/drain 증가를 기록한 뒤 추가 runtime 99개를 종료하고 512×256 slow-observer pressure/RSS 시나리오를 수행한다. validator는 delivery median 10ms·p95 20ms·hang 200ms, exact 1/10/100 행·1초 창·projector counter와 CPU cap, 재attach 원시 표본/요약·한도 정합, active/idle wake, stall 격리, RSS·FD·child/host cleanup을 fail-closed 판정한다. 이 gate는 E3b metadata sampler, 장시간 idle soak나 CR6d 실제 AppKit IME 성공을 뜻하지 않는다.)
- P4 E3a screen token 집중 gate: `zig build test-session-host-e3a` (server/runtime-manager를 Debug·ReleaseFast로 실행해 unchanged token projector 0, admission rollback 뒤 exact retry, change commit 뒤 재투영 0, revision rollover의 fresh snapshot, 화면 무변경 4회 뒤 5번째 metadata cadence publication, 실제 PTY output drain과 resize의 token/wake 전진을 검증한다. 같은 두 모드의 실제 fork host·socket·`/bin/cat` 제품 테스트가 초기 OSC 7/2/5379 event와 후속 input delta를 client Surface까지 고정하고, source boundary가 제품 vtable·read-before-project fence·actual 1/10/100 artifact를 고정한다. 실제 CPU와 slow-observer 격리는 위 macOS 제품 gate가 소유하며 E3b는 포함하지 않는다.)
- P4 E3b runtime metadata sampler 집중 gate: `zig build test-session-host-e3b` (E3a를 상속하고 runtime 단일 source token의 unchanged/stale/change, checked revision→incarnation rollover와 target-only exhaustion fail-close를 Debug·ReleaseFast로 검증한다. runtime-owned 100ms sampler와 output-drain 직후 sampler, stream별 admission rollback/commit, fresh observation·resync의 delivery base 정합, same-PID handoff 복원을 제품 vtable 경계까지 고정한다. `mise run session-host-cr6f-output-wake`의 schema v6 제품 아티팩트는 실제 `/bin/cat` runtime 1·10·100개 steady idle에서 metadata producer/materialization/core-lock 증분 exact 0과 100-runtime 중 단일 변경의 sampler 1회·producer 3 stream·materialization 1회·core-lock 3회를 함께 판정한다.)
- P4 E3c GUI client idle-pump 집중 gate(macOS): `zig build test-session-host-e3c` (ReleaseFast 별도 client process가 독립 제품 host와 generation-backed `RemoteTermBackend`의 실제 `/bin/cat` runtime 1·10·15·100개를 붙인다. 60 idle frame의 client PID CPU와 selected/pump/seal/registry/socket/event raw counter, 100-runtime target marker, client fd·host/socket/directory cleanup을 `tests/artifacts/perf/session-host-client-idle-pump-macos.json`에 남겨 exact-schema validator로 판정한다. 실제 AppKit `DispatchSourceRead` wake 반복 E2E가 추가 green이 되기 전에는 E3c 완료가 아니다.)
- P4 host-backed input parity 집중 gate: `zig build test-session-host-input-parity` (E2c를 상속하고 Debug·ReleaseFast에서 AppSession의 DECSET 1003 exact-mode 및 1000/1002·같은 셀·Shift/Option·chrome 억제, 알 수 없는 ABI modifier 비트의 trap-free 제거, 실제 forkpty host reader의 xterm SGR no-button motion byte, selection scroll-and-extend 뒤 authoritative copy를 검증한다. capability 없는 구 host의 motion 0·selection transaction no-op은 동적 legacy process E2E가 아니라 source-boundary 증거다.)
- P4 N1 bounded notification journal 집중 gate: `zig build test-session-host-notification-journal` (input parity를 상속하고 Debug·ReleaseFast에서 final-address host owner, stable host/runtime/event identity, GUI/OS delivery bit 독립 ack, event/resident/field cap, prepare-before-evict, allocator fail-index rollback과 N2a의 단일 `RuntimeManager` 제품 owner를 검증한다. OSC delivery·daemon-internal macOS sink는 N2b, cold-launch route는 N3 범위이므로 이 gate만으로 background notification 제품 완료를 주장하지 않는다.)
- P4 N2a notification admission 집중 gate: `zig build test-session-host-notification-admission` (N1과 input parity를 상속하고 Debug·ReleaseFast에서 PTY 비신뢰 bytes의 UTF-8/control-sequence sanitizer, normalized cap, OSC 9/777 overflow 분류, generation-CAS OOM/rejection rollback과 runtime 공정성, GUI/OS bit 독립, same-PID handoff의 row/ID/bit/counter 및 allocation/corruption fail-close를 검증한다. config/label과 daemon-internal macOS sink는 N2b, cold route는 N3 범위다.)
- P4 N2b notification delivery 집중 gate: `zig build test-session-host-notification-delivery` (N2a를 상속하고 Debug·ReleaseFast에서 N2b1의 fail-closed metadata/controller·config generation/stable GUI route와 N2b2 daemon-owned OS machine의 typed route, accepted-only OS ack, terminal degraded, 250ms→8s 6회 retry, sibling 공정성, async timeout, journal 축출 뒤 stored-route exact expire, fresh/restore macOS adapter 배선·bare bundle fail-close를 검증한다. 실제 Notification Center 표시는 provisioned signed runner가 필요한 별도 제품 gate이고, N2b3 GUI history 및 N3 cold-click route도 이 gate의 완료 범위가 아니다.)
- CR6e-a1 stalled-peer transport baseline gate(macOS): `mise run session-host-cr6e-baseline` (ReleaseFast 제품 `connectExistingHostUntilObserved`에 harness-owned exact manifest와 실제 Unix listener를 붙여 accept+hello read 뒤 reply를 보류하는 250ms absolute-deadline 행, listener 제거 뒤 10-attempt/9-wait exact-host backoff 행을 실행한다. OS release·machine model·logical CPU, monotonic phase/deadline/end, typed failure, attempt/wait, peer read/close, 전후 `proc_pid_rusage:RUSAGE_INFO_V4`와 `/dev/fd`, exact cleanup을 `tests/artifacts/perf/session-host-cr6e-baseline-macos.json`에 남기고 별도 strict-schema validator가 판정한다. 이 명령은 CR6e-a2 actual-AppKit 반복, CR6e-b 장시간 soak나 성능 상한 완료를 뜻하지 않는다.)
- CR6e-a2 actual-AppKit recovery baseline gate(macOS): `mise run session-host-cr6e-recovery-baseline` (ReleaseFast 앱 5개를 같은 daemon/runtime에 순차 실행해 매번 일반 discovery→행 publication→실제 `NSEvent` click→remote marker render→제품 Quit을 통과한다. 복구 뒤 smoke handshake가 PTY 지연 출력을 발생시키고 실제 `DispatchSourceRead` handler 증가와 handler 진입→Metal frame 뒤 screen probe가 예산 안(`cr6c_appkit_smoke.zig`의 `wake_apply_latency_budget_ns`가 소유한다 — 숫자를 여기 옮겨 적지 않는다)인지를 각 iteration raw 값으로 남긴다. 앱이 받은 iteration identity와 launch/row/click/visible/summary/exit monotonic timestamp, runtime 생존·controller/observer 0, iteration별 고유 before/after PPM 10개, 최종 FD 원복·child 0·daemon/socket/host artifact 정산을 `tests/artifacts/perf/session-host-cr6e-recovery-baseline-macos.json`과 격리 HOME 아래에 남기고 strict-schema validator가 판정한다. 이 opt-in 실제 WindowServer gate는 host 출력 시작부터의 전체 latency·CR6e-b hard cap·장시간 soak나 자동 reconnect 배선 완료를 뜻하지 않는다.)
- macOS 앱 시작→첫 drawable L1 baseline gate: `mise run macos-app-launch-first-drawable` (ReleaseFast 실제 앱 5개를 각각 독립 HOME/XDG/Codex/Claude/TMPDIR/Maru config/session-host root에서 실행한다. parent의 timestamp 환경 게시 직전부터 일반 제품 시작 경로의 첫 성공 Metal draw 직후까지를 재므로 숫자 변환·`setenv`·`fork/exec` 준비를 포함한다. strict artifact는 OS·machine·CPU·실행 전후 안정적인 executable SHA-256, parent/Swift 시작 identity, exact subtraction, frame exact 1을 판정한다. `smokeMode`·workspace restore 차단을 사용하지 않으며 사용자 workspace/host registry를 읽거나 지우지 않는다. baseline-only라 hard cap, GPU completion, first visible pixel, first terminal content, 배포 provenance 완료를 뜻하지 않는다.)
- CR6e-b paired hard-budget gate(macOS): `mise run session-host-cr6e-budget` (CR6e-a1/a2 raw artifact를 새로 만든 뒤 `Mac16,9`·Darwin `25.5.0`·16 logical CPU 환경과 transport RSS/FD/CPU/latency, recovery 단계 latency·identity·capture·authority·cleanup hard cap을 fail-closed 판정한다.)
- CR6e-c3c actual-AppKit 자동 재접속·입력 프레임 baseline gate(macOS): `zig build macos-session-host-cr6e-c3c-appkit` (사용자 상태와 분리된 HOME/host root에서 실제 AppKit keyDown→host-backed PTY/output→marker가 존재하는 상태 뒤의 보장된 Metal submit을 통과하고, strict v2 artifact에 dispatch/submit/차이 raw ns를 남긴다. 이 값은 첫 visible pixel이 아니라 보수적인 제출 상한이며, 현재는 baseline이라 hard latency cap을 주장하지 않는다.)
- CR6e-b long soak(macOS): `mise run session-host-cr6e-soak` (위 pair를 20 batch 반복해 stalled transport 40행과 실제 AppKit recovery 100회를 실행한다. recovery는 batch마다 같은 daemon/runtime을 유지한 채 앱 5개를 순차 실행하며, batch 사이에는 daemon/runtime을 새로 만든다. 각 raw JSON을 `tests/artifacts/perf/session-host-cr6e-soak/`에 보존하고 마지막 validator가 누락·추가 batch 없이 전수 budget/cleanup을 다시 판정한다. 실제 WindowServer를 쓰는 opt-in 전용이며 기본 `check`나 hosted CI에서 skip/pass로 대체하지 않는다.)
- reconnect worker handoff owner 집중 gate(슬라이스 이력 CR6e-c1): `zig build test-session-host-reconnect-worker-owner` (Debug·ReleaseFast에서 app-global 32-host 고정 상한 owner의 same-host coalesce, immutable running receipt, stale generation, copied receipt·slot ABA, queued/running Quit cancellation, 다시 넣은 job 의 대기(`deferQueued`·`claimReady` — 대기 중인 host 가 다른 host 의 job 을 막지 않는다)와 exact-cap을 검증한다. c1은 socket/thread/Client/Runtime pointer와 제품 caller가 0이며 c2 worker issuer·c3 main-owner publication 전에는 자동 reconnect 완료를 뜻하지 않는다.)
- 재접속 재시도 정책 gate: `zig build test-reconnect-retry-policy` (std-only, `check-boundaries` 에 포함). 다시 넣는 재접속 job 의 대기(1·2·4·8·16·30 초)와 새 데드라인(대기 뒤에도 접속 예산 5 초 전체), host 별 연속 횟수, 시간 초과는 끝없이·그 밖의 실패는 연속 6 번까지를 잰다 — 2026-10-07 잠자기 뒤 `deadline_exceeded` 로 재접속을 영영 포기하던 사고의 값 판정자다([persistent-session-host.md](persistent-session-host.md) 「잠자기 뒤 재접속을 포기하지 않는다」).
- reconnect worker issuer 집중 gate(슬라이스 이력 CR6e-c2): `zig build test-session-host-reconnect-worker-issuer` (Debug·ReleaseFast에서 c1 `{Key, Snapshot}`의 exact-host·absolute-deadline 보존, `connectExistingHostUntil` 단일 호출, host-gone/deadline/retry-later 분류, move-only candidate completion의 copied/stale/duplicate take 거부와 abandon exact-once close를 검증한다. c2의 thread/queue·AppSession caller는 0이며 c3 worker 수명·main-owner publication 전에는 frame-thread block 0이나 자동 reconnect 완료를 뜻하지 않는다.)
- CR6e-c3a main-owner candidate adoption 집중 gate: `zig build test-session-host-cr6e-c3a` (Debug·ReleaseFast에서 128-bit incident nonce, HostPool membership/old connection generation, exact bound runtime admission과 absolute deadline을 모두 재검증하고, stale candidate의 ownership/runtime mutation 0 및 성공 candidate의 기존 CR5 final-address job 이전을 검증한다. c3a에는 thread/queue/Quit join·AppSession caller·CR5 transaction driver·actual disconnect E2E가 없으므로 자동 reconnect 완료를 뜻하지 않는다.)
- CR6e-c3b worker/coordinator 집중 gate: `zig build test-session-host-cr6e-c3b` (Debug·ReleaseFast에서 app-global로 설치될 단일 worker lane의 condition wake, c2 `Completion` final-address 직접 기록, invalid order 선행 거부, retained completion backpressure, idle 및 completion-retained Quit join/consume 순서와 c3b2a의 c1 선예약·실패 철회·prepared admission 선행 검증·최초 identity coalesce·physical/logical final-address receipt 왕복, c3b2b의 failed completion all-runtime bound admission 정산, actual daemon candidate의 coordinator→CR5 adoption→terminal lease 정산 E2E와 actual shared-Client CR5 frame당 closed-state 1단계 driver를 검증한다. 이 gate에는 아직 AppSession caller와 actual AppKit disconnect E2E가 없으므로 c3b 또는 자동 reconnect 완료를 뜻하지 않는다.)
- 서명된 session-host caller-attested N-1→current live-upgrade E2E(macOS, 릴리스 아티팩트 필요): `zig build test-session-host-signed-upgrade -Dsession-host-signed-n1-exe=/절대경로/N-1/maru -Dsession-host-signed-current-exe=/절대경로/current/maru -Dsession-host-release-test-uuid=<trusted-run이 만든 lowercase-RFC4122-v4-UUID>`. 두 실행 파일은 서로 다른 SHA-256, current UID가 소유하고 group/other-writable이 아닌 executable, strict codesign 통과 및 Apple certificate/team을 포함한 exact designated requirement 일치를 만족해야 한다. 하네스는 별도 release manifest나 binary version을 읽어 두 파일의 release 인접성/방향을 스스로 증명하지 않으므로, 현재 명령 성공만으로 frozen N-1 provenance를 주장할 수 없다. release job이 immutable manifest의 semver/tag/commit, protocol/handoff schema, bundle/build identity, SHA와 signer를 leaf에 교차검증해야 최종 release gate가 된다. 하네스는 supervised N-1 제품 daemon에 echo를 끈 실제 PTY child를 만들고 pre/post child-output marker, 같은 host PID·child PID·`host_id`·`runtime_id`, `upgrade_epoch + 1`, target build ID, `committed/none` 및 upgrade capability 유지를 자동 단언한다. 복원 뒤에는 raw stream attach가 아니라 GUI 제품 경계인 `RemoteRuntime.attachExisting`으로 saved exact runtime ID를 재접속하고, 그 객체의 최초 full-state와 input/delta 경로로 pre/post marker를 확인한다. 이어 PTY 종료 marker로 shell을 종료하고, host-owned reap 뒤 exact runtime ID가 inventory에서 연속 두 번 사라지며 direct child도 사라졌는지 확인한다. wire가 exit status를 노출하지 않으므로 숫자 23 자체는 관측 증거로 주장하지 않는다. `zig-out/session-host-signed-upgrade/summary.json`은 canonical `maru.session-host-signed-upgrade-e2e.v2` leaf이며 trusted run의 exact `test_uuid`, predecessor/candidate executable SHA-256, signer requirement digest, runtime set, GUI exact reattach와 runtime reap/inventory 제거 증거를 남기고 시작할 때 이전 leaf를 제거한다. UUID·실행 파일 입력이 없거나 signer가 맞지 않으면 skip하지 않고 실패한다. 이 성공 경로 하나만으로 frozen N-1 provenance·최대치 multi-runtime·앱 재실행 orchestration/soak를 완료로 보지 않는다.
- 서명된 near-max multi-runtime 제품 restore E2E(macOS, 같은 릴리스 아티팩트와 `-Dsession-host-release-test-uuid=...` 필요): `zig build test-session-host-signed-upgrade-near-max -Dsession-host-signed-n1-exe=/절대경로/N-1/maru -Dsession-host-signed-current-exe=/절대경로/current/maru -Dsession-host-release-test-uuid=<같은 trusted-run UUID>`. `max_runtime_count - 1`인 실제 PTY 255개를 만들고 한 attempt로 전량 restore한 뒤 typed inventory exact set, 각 ID의 `RemoteRuntime.attachExisting` 최초 화면과 고유 post input/delta, 모든 child reap과 최종 empty inventory를 검증한다. `zig-out/session-host-signed-upgrade-near-max/summary.json`은 같은 UUID와 runtime count 및 정렬된 exact ID set digest를 가진 두 번째 canonical v2 leaf다. 1-runtime gate나 codec fixture 성공으로 이 부하 gate를 대체하지 않는다.
- session-host Release evidence 집중 gate: `zig build test-session-host-release-evidence` (OS 중립 `release_evidence.zig`의 `maru.session-host-release-evidence.v1` canonical `baseline_a | upgrade_b` parser/writer를 Debug·ReleaseFast로 검증한다. role별 exact gate set, canonical UUID v4, repository/release/source/build run-attempt, DMG·frozen executable과 B predecessor 결속, 1-runtime/near-max leaf 교환·재사용 거부, 두 leaf의 signer requirement↔caller expected designated-requirement exact 결속, 모든 scope의 malformed/duplicate/unknown/missing/cap과 allocation fail-index가 범위다. 실제 leaf 파일의 no-follow 읽기·aggregate exclusive publication, signed app leaf 실행, artifact attestation, GitHub Release workflow 배선 또는 별도 G3 default-on evidence 완료를 뜻하지 않는다.)
- session-host Release evidence filesystem 집중 gate: `zig build test-session-host-release-evidence-files` (macOS actual filesystem에서 profile별 leaf를 기존 no-follow·bounded file adapter로 읽고 opened inode alias를 거부한 뒤 canonical core로 조립하여 absent output에만 exclusive atomic publication하는 `release_evidence_files.zig`를 Debug·ReleaseFast로 검증한다. 조립 gate의 symlink·hardlink alias, malformed·identity mismatch, 기존 output과 allocation fail-index publication 0이 범위다. 하위 file adapter의 special/oversize/read-drift 계약은 `test-session-host-release-adapter-files`가 별도로 소유하며, caller identity의 GitHub provenance, signed leaf 생산, artifact attestation 또는 release workflow 배선 완료를 뜻하지 않는다.)
- protected-run remote Release verifier 집중 gate: `zig build test-session-host-release-adapter-remote-release-verifier` (current protected context와 checkout 전 pinned GitHub CLI, 하나의 deadline으로 timing provenance→immutable Release fence→exact-ID 네 asset→attestation/semantic→final verdict를 순서대로 조립하고, 단계별 실패의 후속 호출 0·역순 cleanup·cleanup 실패의 성공 거부를 Debug·ReleaseFast에서 검증한다. product/workflow source gate는 token zeroize·zero-output·read-only 배선을 고정한다. 실 GitHub network wall time과 전체 remote success actual-process는 병합 뒤 protected `v*` tag job에서만 인정하며 pass-record publication과 signed N-1→current U5 E2E는 후속이다.)
- session-host held evidence input 행(macOS): `zig build test-session-host-release-adapter-files` (`PinnedReleaseFile.readHeldAlloc`이 final pathname identity를 전후 검증하면서 실제 bytes는 기존 held fd에서 bounded exact read하고 최초 inode/size/SHA와 EOF를 다시 결속한다. actual filesystem에서 exact bytes/identity, copied owner, pathname replacement 보존, cap과 allocation failure publication 0을 Debug·ReleaseFast로 검증한다. manifest semantic authoring과 GitHub upload는 후속 gate다.)
- session-host candidate manifest authoring 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-manifest` (trusted candidate/product/source/compatibility와 held evidence, role B predecessor authority graph에서만 canonical manifest와 exact asset set을 유도하고 encode+self-parse 뒤 output open 직전에 최초 fixed snapshot을 재검증한다. caller role/profile/identity/signing/compatibility/result scalar 0, copied/pre-owned/alias owner, malformed·교환 evidence, authority/path drift, 기존 output과 allocation fail-index publication 0 및 held manifest inode 반환을 Debug·ReleaseFast actual filesystem에서 검증한다. aggregate attestation, draft attach/publish와 frozen signed U5 제품 E2E는 후속 gate다.)
- session-host 단일-subject attestation action 정적 gate: `zig build test-session-host-release-attestation-action` (local composite action이 canonical absolute regular file 하나만 받아 pre/post device·inode·link-count·size·SHA를 결속하고 `actions/attest@1e69f48acb82d1966a394da916b4c1698aa569d6` provenance mode를 정확히 한 번 호출하는지 검증한다. glob·CSV 목록·symlink·hardlink·control character와 caller predicate/digest/action-ref 입력은 거부한다. live workflow의 권한·호출 순서와 GitHub service 성공은 후속 wiring gate다.)
- session-host candidate pair attestation action 집중 gate: `zig build test-session-host-release-candidate-attestation-action` (DMG→frozen executable 두 subject를 하나의 live stage/Actions step으로 묶고 기존 single-subject action만 exact once씩 재사용하며, 전체 구간 subject fence와 두 bundle의 canonical regular single-link·16 MiB 상한·네 vnode distinct를 만족한 뒤에만 두 locator를 함께 출력하는지 Linux·macOS actual filesystem에서 검증한다. 실제 GitHub attestation service와 workflow checkpoint 배선은 후속이다.)
- session-host authored attestation action 집중 gate: `zig build test-session-host-release-authored-attestation-action` (기존 baseline pair leaf의 actual filesystem fence와 함께, live stage owner가 `admit→credential-free select→profile 2/3 payload→credential-free final fence→commit` 순서를 쓰는지 고정한다. action-local commit helper의 baseline/upgrade 성공, selector·payload·fence terminal failure, profile/timing 모순과 checkpoint 실패를 actual process로 검증하며 final-fence가 재검증한 bundle pathname 세 개만 성공 checkpoint 뒤 공개한다. release workflow의 fixed pathname superset과 SHA-256-pinned `gh` 배선, 제품 selector install target도 source gate로 고정한다. GitHub OIDC/network와 protected-B signed 실측은 후속이다.)
- session-host stage-4 이후 resume authority product 집중 gate: `zig build test-session-host-release-adapter-candidate-resume-authority-product` (retained preparation reopen→aggregate four-bundle semantic verification→manifest의 DMG/frozen/evidence와 aggregate 관측 cross-binding→current draft 재인증→ready draft 채택을 하나의 final-address transaction과 deadline으로 묶고, bundle verifier의 token 0·current API 직전 local fence·실패 cleanup과 durable bytes 보존을 Debug·ReleaseFast에서 검증한다. fixture는 harness-owned `mkdtemp`만 사용하며 실제 앱 session-host 상태나 GitHub release를 건드리지 않는다.)
- session-host exact draft asset attachment 집중 gate(macOS): `zig build test-session-host-release-adapter-draft-assets` (exact `DraftAuthority.id`에 canonical manifest가 지목한 DMG→frozen executable→evidence→manifest 네 distinct held inode를 pathname 재open 없이 fd-streaming하고 strict upload response와 전후 typed graph를 결속한다. exact request/body/order, shared deadline, copied/pre-owned/alias owner, drift·duplicate·partial failure와 remote mutation 뒤 cleanup-required/remote-state-unknown 비재시도 상태를 Debug·ReleaseFast에서 검증한다. redownload validator, publish와 live workflow는 후속 gate다.)
- session-host exact draft asset redownload 집중 gate(macOS): `zig build test-session-host-release-adapter-draft-redownload` (ready draft/attached asset owner와 네 held file·typed attestation graph에서 exact asset ID를 유도해 DMG→frozen executable→evidence→manifest를 octet-stream으로 다시 읽고, body를 저장하지 않는 bounded streaming byte-count/SHA-256으로 원본과 결속한다. exact argv/clean environment/order, oversized·short·foreign body, timeout, copied/pre-owned/alias owner와 전후 authority drift publication 0을 Debug·ReleaseFast에서 검증한다. publish, post-publish attestation과 live workflow는 후속 gate다.)
- session-host exact draft publication 집중 gate(macOS): `zig build test-session-host-release-adapter-draft-publish` (ready attachment/redownload와 전체 typed graph에서 exact draft ID와 네 asset을 유도해 `draft=false` 단일 PATCH만 실행하고, strict published immutable response의 ID/tag/source/lifecycle 및 exact asset ID/name/size/digest/content-type 집합을 결속한다. clean argv/environment, shared deadline, copied/pre-owned result, duplicate asset authority, parser allocation fail-index, mutation 전 두 authority snapshot allocation failure의 mutation 0·empty 상태, 응답 후 snapshot allocation failure의 cleanup-required 상태, drift와 mutation 뒤 remote-state-unknown/cleanup-required 비재시도 상태를 Debug·ReleaseFast에서 검증한다. post-publish attestation과 live workflow는 후속 gate다.)
- session-host post-publish release attestation 집중 gate(macOS): `zig build test-session-host-release-adapter-post-publish-attestation` (ready `PublishedRelease`와 publication이 소비한 ready `DraftAssets`·`RedownloadValidation` 및 attachment 권위 graph에서 release/manifest/네 asset을 다시 유도하고, bounded tag chain을 source commit까지 수렴시킨 뒤 exact release verify 1회와 held DMG→frozen executable→evidence→manifest verify-asset 4회를 같은 deadline으로 수행한다. tag-ref/source 분리, 각 child 전후 CLI·inode·전체 graph fence, copied/pre-owned/alias result, drift·foreign capture·child/timeout/allocation failure의 publication 0을 Debug·ReleaseFast typed composition에서 검증한다. actual held filesystem 재검증은 이 owner가 호출하는 draft-assets gate가 소유하며, live workflow와 frozen signed U5 제품 E2E는 후속이다.)
- session-host post-publish aggregate retention 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-aggregate-retention` (sealed `VerifiedRelease`를 reopened aggregate·canonical manifest의 protected context와 네 artifact digest에 다시 결속한 뒤 retained directory를 exclusive cleanup tomb으로 바꾸고 tomb pathname을 held directory identity에 다시 결속한 후 다섯 held entry를 역순 삭제한다. Debug·ReleaseFast에서 실제 filesystem 삭제와 12회 삭제 primitive 구간 timing sample, foreign manifest name·hardlink·rename 전 directory replacement 보존, rename 직후 tomb replacement의 unlink 0, 모든 cleanup 단계 실패의 monotonic suffix 재시도, copied/corrupt owner와 descriptor-close 불확실성의 non-retry를 검증한다. harness 임시 directory와 synthetic receipt만 사용하며 실제 GitHub release·credential·앱 session-host를 읽거나 수정하지 않는다. executable stage-8 command, workflow 배선, abrupt process death 뒤 cleanup tomb 재발견과 frozen signed U5 E2E는 후속이다.)
- session-host action-stage checkpoint CLI 집중 gate(macOS): `zig build test-session-host-release-workflow-checkpoint-cli` (제품 checkpoint executable의 closed `admit|commit` argv와 GitHub context 환경을 검증하고 harness-owned private root에서 candidate/authored stage의 fresh-process 성공·실패 commit, context/root/leaf drift, skip·reverse·replay와 stdout 0을 Debug·ReleaseFast로 확인한다. 실제 앱 session-host 상태·GitHub release·credential은 건드리지 않는다.)
- session-host baseline-A candidate evidence authority 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-baseline-evidence` (trusted candidate evidence identity와 backing file/product/source authority에서 common identity를 fixed snapshot으로 유도하고, baseline 두 leaf의 canonical aggregate 조립 뒤 output open 직전에 exact authority를 다시 검증한다. caller common/profile 입력, copied/pre-owned/alias owner, allocator callback identity drift, malformed·교환 leaf, 기존 output과 allocation fail-index publication 0 및 held output inode 반환을 Debug·ReleaseFast actual filesystem에서 검증한다. signed leaf 실행, aggregate attestation, manifest/draft publication과 frozen U5 제품 E2E는 후속 gate다.)
- session-host baseline-A signed leaf transaction 집중 gate: `zig build test-session-host-release-adapter-candidate-baseline-phase` (하나의 absolute deadline과 trusted candidate identity 아래 initial 재검증→default-false→재검증→signed-app-quit→재검증→aggregate→final candidate/deadline 검증의 닫힌 순서, 모든 setup 실패의 attempted-child 역순 cleanup, cleanup failure terminal 승격과 성공 owner 보존을 Debug·ReleaseFast에서 검증한다. 제품 leaf runner와 trusted workflow caller는 후속이다.)
- session-host baseline-A product execution ownership core 집중 gate: `zig build test-session-host-release-adapter-candidate-baseline-product` (preserved candidate/work root 아래의 app main·bundled CLI·서로 다른 child root 유도, copied/pre-owned owner의 callback 전 거부, shared deadline/order, callback 전 attempt 기록, 성공 owner 보존과 역순 cleanup/retry set을 Debug·ReleaseFast에서 검증한다. concrete typed authority와 app/frozen byte·signer 결속, actual filesystem leaf runner/aggregate publisher, workflow caller와 artifact attestation은 후속이다.)
- session-host baseline-A preserved candidate app authority 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-baseline-app` (`CandidateProduct`의 frozen SHA·designated-requirement digest에 보존 `Maru.app` main·bundled CLI의 held no-follow executable identity를 결속하고, main digest/signer 불일치, symlink·hardlink·같은 inode, candidate/path drift와 copied/pre-owned/alias owner를 Debug·ReleaseFast actual filesystem에서 child 실행 전에 거부한다. 실제 앱/CLI 실행, 격리 session root, leaf/evidence publication과 workflow caller는 후속이다.)
- session-host baseline-A runner workspace 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-baseline-workspace` (기존 descriptor-owned workspace SSOT로 private 0700 root를 만들고 두 HOME·두 leaf·aggregate exact path를 final-address owner에 봉인한다. ambient HOME/config·실제 `/tmp/maru-<uid>`를 유도하지 않으며 copied/pre-owned/alias, root 교체·잔여물에서 foreign deletion 0과 cleanup retry authority를 Debug·ReleaseFast actual filesystem으로 검증한다. substrate의 sync failure retry는 기존 pre-publish workspace gate가 소유한다. 실제 child와 leaf/aggregate publication은 후속이다.)
- session-host release Zig toolchain 권위 집중 gate(macOS): `zig build test-session-host-release-adapter-zig-toolchain-authority` (protected tag와 같은 source SHA의 GitHub-hosted macOS ARM64 runner에서 mise 뒤 workflow가 고정한 canonical absolute Zig pathname·size·SHA-256을 final-address owner로 결속하고, executable mode와 held/path/parent identity를 실행 전후 재검증한다. exact `0.17.1` version과 capture 순서는 workflow contract gate가 고정한다. copied/pre-owned owner, symlink·hardlink alias·mode/size/bytes/parent drift는 실패한다. 로컬 빌드·업그레이드는 이 공식 release evidence 권위를 요구하지 않는다.)
- session-host baseline-A leaf process adapter 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-baseline-child` (closed kind 하나가 typed candidate identity에서 UUID·digest를 유도하고, 보존 app/workspace authority의 exact 경로로 해당 build entrypoint만 held source cwd·고정 system PATH+비쓰기 HOME+source-local Zig cache의 closed environment·single remaining deadline 아래 실행하는지 Debug·ReleaseFast에서 검증한다. Zig executable은 raw caller pathname이 아니라 위 final-address toolchain authority에서만 오며 child 실행 직전·직후 재검증한다. authority snapshot, leaf 사전 부재와 exit 0 뒤 regular `0600` exact leaf, foreign capture·drift·기존/누락/symlink/public leaf·timeout/nonzero exit의 성공 0이 범위다. 두 child 순서·aggregate publication·cleanup retry owner와 live release workflow의 전체 phase 배선은 후속이다.)
- session-host baseline-A production runner 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-baseline-runner` (이미 보존된 candidate/app/workspace/toolchain/source 권위만 빌려 기존 product phase에 실제 두 leaf adapter와 aggregate publisher를 연결하고, caller scalar/path 재제출 0, 하나의 deadline, 성공 산출물 보존, 모든 fail-index의 aggregate→signed-app-quit→default-false exact child 역순 cleanup과 실패 retry set을 Debug·ReleaseFast에서 검증한다. 실제 filesystem 권위·publication은 runner가 호출하는 app/workspace/child/evidence 집중 gate가 각각 소유하며, app/workspace 생성, artifact attestation, manifest/draft publication과 live workflow 호출은 후속이다.)
- session-host upgrade-B candidate evidence authority 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-upgrade-evidence` (candidate identity와 authenticated predecessor identity의 backing authority graph에서 common·predecessor·signing requirement를 fixed snapshot으로 유도하고, 두 upgrade leaf의 canonical aggregate bind 뒤 output open 직전에 전 authority와 held inode를 다시 검증한다. caller identity scalar, copied/pre-owned/alias owner, allocator callback drift, malformed·교환 leaf, 기존 output과 allocation fail-index publication 0 및 held output inode 반환을 Debug·ReleaseFast actual filesystem에서 검증한다. signed leaf 실행, aggregate attestation, manifest/draft publication과 frozen U5 제품 E2E는 후속 gate다.)
- session-host upgrade-B signed leaf transaction 집중 gate: `zig build test-session-host-release-adapter-candidate-upgrade-phase` (하나의 absolute deadline 아래 initial candidate+predecessor 재검증→signed 1-runtime→재검증→signed near-max→재검증→canonical aggregate→final authority/deadline fence의 닫힌 순서, 각 fail-index의 aggregate→near-max→one 역순 best-effort cleanup과 cleanup failure 승격을 Debug·ReleaseFast에서 검증한다. actual signed child·filesystem authority production runner, live profile/checkpoint와 protected B tag E2E는 후속이다.)
- session-host upgrade-B 격리 workspace·signed child 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-upgrade-child` (descriptor-owned private root의 one/near-max HOME·leaf·aggregate·predecessor executable exact path, 봉인된 `0400` predecessor download의 authority-bound `0500` single-link 실행 사본과 copy I/O fail-index, candidate와 authenticated predecessor backing owner에서 유도한 N-1/current executable·trusted UUID, 닫힌 `1 | near-max` argv/environment, shared deadline과 pre/post authority/toolchain fence, exact private `0600` leaf를 Debug·ReleaseFast에서 검증한다. 실제 signed 1/255 PTY 실행과 child/phase monotonic timing은 protected B tag에서만 수행하고 별도 diagnostic으로 남기며, profile runner·checkpoint·publication과 U5 완료는 후속이다.)
- session-host candidate compatibility authority 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-compatibility` (final-address candidate files/product와 held frozen parent authority에서 `__session-host --release-compatibility`를 shared deadline으로 실행하고 current 검증과 같은 canonical parser를 사용해 frozen SHA·release/source/build identity와 compatibility를 fixed owner로 유도한다. 실행 전후 inode·parent seal·candidate graph 재검증, copied/pre-owned/alias owner, foreign capture, timeout, malformed/noncanonical output과 executable/parent/candidate drift publication 0을 Debug·ReleaseFast에서 검증한다. manifest authoring과 signed frozen 제품 E2E는 후속 gate다.)
- session-host upgrade failure matrix 첫 집중 gate(macOS): `zig build test-session-host-upgrade-failure-matrix`. U3 same-PID process failure 14개와 U5 zero-runtime/non-empty PTY 제품 rollback activation을 함께 실행한다. boundary inventory가 corrupt/divergent handoff, preflight fail/hang, exec 반환, adoption/path swap, 연속 rollback, promotion failure 및 두 제품 rollback leaf의 exact 포함을 고정한다. 이는 첫 named matrix이며 signed frozen artifact나 아직 포함되지 않은 manifest/socket/FD failure까지 검증했다고 주장하지 않는다.
- session-host upgrade component failure matrix 두 번째 집중 gate(macOS): `zig build test-session-host-upgrade-component-failure-matrix`. `handoff_store` 9개, `exec_fd_set` 6개, `host_authority` 3개, `upgrade_target` 5개의 exact module test를 함께 실행하고 boundary inventory가 네 source의 test title·개수와 build dependency를 고정한다. existing component seam과 reserved handoff syscall-boundary/cleanup identity/실제 kernel permission·non-empty 연속 실패 처리가 release 검증에서 빠지지 않게 하지만 socket/product coordinator end-to-end 주입까지 증명하지 않는다.
- session-host reserved handoff failure 집중 gate(macOS): `zig build test-session-host-upgrade-reserved-handoff-failures`. 제품 `commitReserved`의 primary/backup sync, attempt directory 두 sync, 두 unlink, attempt rmdir, owner sync를 test-only one-shot seam으로 각각 실패시켜 `Pair` 비게시, fd 정리, owner-pinned attempt residue 0을 검증한다. 실제 kernel disk fault나 cleanup syscall의 연속 실패 fail-stop을 대체하지 않는다.
- session-host reservation cleanup failure 집중 gate(macOS): `zig build test-session-host-upgrade-reservation-cleanup-failure`. reserved primary pathname을 다른 inode로 교체한 뒤 `Reservation.cancel`이 replacement를 보존하고 `CleanupFailed`를 반환하면서 original/backup/attempt/owner/readback fd를 모두 닫고 terminal inactive가 되는지 검증한다. coordinator의 cleanup 오류가 `invariant_violation`으로만 수렴하는 source boundary를 함께 고정하지만, outer-loop process fail-stop E2E나 여러 실제 kernel cleanup syscall fault 주입을 대체하지 않는다.
- session-host coordinator cleanup fail-stop 집중 gate(macOS): `zig build test-session-host-upgrade-coordinator-cleanup-fail-stop`. coordinator-private test hook이 budget reservation 직후 primary identity를 교체해 reserved commit 실패와 cleanup 실패를 연속 발생시키고, 실제 `processArmed`가 최종 `invariant_violation`을 반환하는지 검증한다. 같은 gate는 `upgrade_loop`가 그 결과를 `fail_stop`으로만 분류하는 exact test를 함께 실행한다. 실제 daemon process exit/socket closure E2E는 아직 대체하지 않는다.
- session-host 실제 kernel cleanup 연속 실패 집중 gate(macOS): `zig build test-session-host-upgrade-kernel-cleanup-faults`. 같은 named gate의 component 행은 실제 reserved attempt 디렉터리를 읽기 전용으로 바꾼 뒤 제품 `Reservation.cancel`을 실행해 pinned primary/backup 제거 syscall의 `EACCES`와 non-empty attempt 제거 syscall의 `ENOTEMPTY`를 관측하고, aggregate `CleanupFailed`, terminal inactive와 열린 fd 전량 회수를 검증한다. process 행은 ambient env나 MRSH test command가 아닌 `builtin.is_test` typed fixture로 같은 실제 filesystem 조건을 제품 coordinator에 만들고 `invariant_violation`→outer-loop `fail_stop`→daemon `ManifestFailed` nonzero exit, sibling/listener/socket/owner lease 폐쇄를 검증한다. component의 exact errno와 process의 종료 증거를 합쳐 해석하며, process 결과만으로 각 errno를 직접 관측했다고 주장하지 않는다. disk-full/fsync와 signed frozen release artifact는 별도 미검증 범위다.
- session-host 실제 disk-full admission 집중 gate(macOS): `zig build test-session-host-upgrade-disk-full-admission`. user-owned HFS+ disk image에 실제 fork daemon의 owner directory를 두고 target staging이 끝난 뒤 coordinator-private `builtin.is_test` fixture가 incompressible filler를 실제 `ENOSPC`까지 쓴다. 이어지는 제품 `budget_admission.prepare`가 quiesce 전에 `resumed/state_too_large`로 끝나고, accepted drain의 기존 sibling은 typed 폐쇄되지만 새 연결의 같은 PID `host.info`, attempt status와 exact runtime inventory가 계속 살아 있으며 reservation residue가 없음을 검증한다. fixture는 ambient env, MRSH command와 공개 coordinator `Context`를 넓히지 않고 syscall 결과를 합성하지 않는다. 이 gate는 actual write-side ENOSPC만 닫으며 delayed fsync fault와 signed frozen release artifact는 별도 미검증 범위다.
- session-host release manifest 집중 gate: `zig build test-session-host-release-manifest` (OS 중립 `release_manifest.zig`의 canonical A/B JSON round-trip, 모든 scope의 duplicate/unknown/trailing 거부, manifest/scalar 선행 상한, closed repository/release/source/build/compatibility/signing 정책, 정렬 architecture, asset role exact-count·basename·SHA·size, evidence asset 결속과 allocation fail-index unwind를 Debug·ReleaseFast로 검증한다. typed observation policy는 실제 canonical manifest bytes와 SHA, repository/release/source/build, frozen executable SHA에 결속한 compatibility/signing, regular/no-follow asset, artifact attestation subject name/digest, DMG 내부 executable, evidence summary SHA와 candidate executable, published immutable predecessor A의 canonical bytes와 release attestation asset set을 교차검증한다. publication policy는 같은 manifest/run identity 아래 trusted protected tag 환경, pinned Action, no-clobber, immutable B predecessor, manifest exact-one과 attached/release-attested asset exact-set, candidate attestation부터 post-publish release attestation까지의 exact 순서를 검증한다. GitHub API·codesign·DMG 명령을 수행해 이 typed input을 만드는 executable adapter와 release workflow 배선은 후속 슬라이스이므로 이 gate만으로 immutable release provenance 또는 G3 출하 준비 완료를 주장하지 않는다.)
- session-host GitHub tag-chain resolver 집중 gate: `zig build test-session-host-release-adapter-git-resolver` (final-address `Backing`이 소유한 caller-sized `[]Sha` 길이를 annotated object 상한으로 사용해 lightweight/nested tag가 exact manifest commit으로 수렴하는지, 0-hop 정책, self/earlier cycle, depth exhaustion, foreign current object/commit, replay·copied resolver/backing·cross-resolver reuse·owner/backing overlap·결속 뒤 descriptor drift fail-close를 Debug·ReleaseFast에서 검증한다. 제품 최대 깊이 선택, GitHub API transport와 executable authority는 검증하지 않는다.)
- session-host GitHub workflow run 응답 집중 gate: `zig build test-session-host-release-adapter-github-run` (현재 Actions context와 REST 응답의 exact run ID/attempt, push event, source SHA, canonical release workflow tag path, in-progress/null lifecycle, empty PR set, repository/head-repository 동일성을 Debug·ReleaseFast 및 allocation fail-index에서 검증한다. 이미 캡처된 REST bytes의 component 의미만 검증하며 API transport 권위나 현재 job의 protected `release` environment 통과 증거는 아니다.)
- session-host GitHub release environment 응답 집중 gate: `zig build test-session-host-release-adapter-github-environment` (exact nonzero `release` environment identity, 관리자 bypass 불가, 1~43,200분 wait timer, 1~6명의 typed/nonzero reviewer, mutually-exclusive branch policy와 unknown future rule의 비권위 보존을 Debug·ReleaseFast 및 allocation fail-index에서 검증한다. 이미 캡처된 REST bytes의 component 의미만 검증하며 현재 workflow job이 그 environment protection을 통과했다는 증거나 API transport 권위는 아니다.)
- session-host GitHub release deployment 결속 집중 gate: `zig build test-session-host-release-adapter-github-deployment` (attempt-scoped jobs의 exact current release signing job과 source/tag/environment로 좁힌 deployment 및 각 status 전체 이력을 함께 해석해 공식 `pending`과 exact-one `in_progress`, exact-one job URL 결속을 Debug·ReleaseFast 및 allocation fail-index에서 검증한다. REST가 보장하지 않는 배열 순서나 비공식 `waiting` 값을 권위로 쓰지 않는다. 이미 캡처된 component bytes의 의미만 검증하며 API transport·pagination·현재 실행 executable·workflow 배선을 대신하지 않는다.)
- session-host GitHub API transport 집중 gate(macOS): `zig build test-session-host-release-adapter-github-transport` (closed request enum이 exact repository/run/release/tag/environment/deployment endpoint와 GET/header를 만들고 collection에는 `per_page=100`+`--paginate --slurp`를 강제한다. bounded page flattening과 jobs `total_count` 완결성, complete JSON/scalar cap, token control/size 검증, clean `GH_TOKEN`+`GH_PROMPT_DISABLED` 환경, supplied-buffer capture provenance, stdout-only protocol bytes, absolute exec·positive timeout·process-group kill을 Debug·ReleaseFast 실제 process와 injected executor 11개 행으로 검증한다. caller가 넘긴 GitHub CLI executable의 공급망 권위와 release workflow 배선은 후속 경계다.)
- session-host GitHub CLI executable 권위 집중 gate(macOS): `zig build test-session-host-release-adapter-github-cli-authority` (공식 GitHub Release CI의 checkout 전 canonical absolute path+lowercase SHA-256 capture 계약, exact GitHub-hosted macOS ARM64 runner observation, no-follow regular executable의 device/inode/size/digest와 transport 직전 재검증을 Debug·ReleaseFast 실제 filesystem에서 검증한다. 로컬 빌드·앱 인증서 upgrade는 범위 밖이며 release workflow의 실제 capture/transport 배선은 후속 gate다.)
- session-host release adapter absolute deadline 집중 gate(macOS): `zig build test-session-host-release-adapter-deadline` (한 phase의 positive budget과 단일 `CLOCK_MONOTONIC` 관측에서 final-address `Deadline`을 exact once 만들고, non-increasing remaining, exact expiry, rollback·overflow·zero/negative budget, copied/pre-owned owner를 Debug·ReleaseFast에서 검증한다. 하위 GitHub/Apple composition의 pointer 배선과 전체 executable/workflow 완료는 후속 gate가 소유한다.)
- session-host current GitHub release 권위 집중 gate(macOS): `zig build test-session-host-release-adapter-github-current-release-authority` (strict context↔canonical manifest를 외부 호출 전 결속하고 repository/run/protected environment/deployment 전체, authenticated paginated release 목록의 exact-one mutable draft, 최대 8-hop tag chain을 하나의 absolute deadline과 request 직전 pinned-CLI 재검증으로 조립한다. published 전용 tag-name endpoint나 목록 order/latest를 draft 권위로 쓰지 않는다. predecessor/current가 공유하는 owned tag-chain helper, lightweight/1/8-hop, 9-hop/cycle/mismatch, reusable response buffer, copied owner·CLI/child/allocation failure의 부분 publication 0을 Debug·ReleaseFast에서 검증한다. current manifest attestation, Apple 제품 관측, summary/executable/workflow 배선은 후속 범위다.)
- session-host current manifest attestation 집중 gate(macOS): `zig build test-session-host-release-adapter-github-current-manifest-attestation` (current B canonical bytes를 strict context와 move-only current release authority에 결속하고, 기존 descriptor-owned `ManifestFile`의 canonical name/computed SHA와 before/after identity·0400·link-count-1을 재검증하면서 pinned CLI의 exact artifact attestation을 실행한다. role/predecessor/context/current authority/file mismatch, copied owner, CLI/attestation/allocation failure의 publication 0을 Debug·ReleaseFast에서 검증한다. certificate·subject 세부 변조는 재사용하는 `test-session-host-release-adapter-github-attestation`이 소유하며, Apple 제품 관측, summary/executable/workflow 배선은 후속 범위다.)
- session-host published-A manifest attestation 집중 gate(macOS): `zig build test-session-host-release-adapter-github-manifest-attestation` (`verify-predecessor`가 현재 protected tag context와 exact role-A manifest를 직접 결속하고 artifact attestation을 검증한다. 아직 없는 successor B의 predecessor를 합성하지 않으며 role B/predecessor 존재/context·file drift, copied owner, deadline/result/output·context backing과 pinned CLI owner를 포함한 전 입력 alias, shared deadline·CLI·attestation/allocation failure의 publication 0을 Debug·ReleaseFast에서 검증한다. 전체 verify-predecessor transaction과 workflow/U5 E2E는 후속 범위다.)
- session-host GitHub release attestation 집중 gate(macOS): `zig build test-session-host-release-adapter-github-release-attestation` (published immutable release statement의 exact repository/release/tag/tag-ref와 공개 시점에 붙은 manifest 내부 세 asset 및 canonical manifest 파일 자체, 총 네 attached artifact의 name/SHA-256 exact set을 결속한다. release/verify-asset closed argv, clean token environment, local basename 선택, malformed·missing·duplicate·additional subject, allocation fail-index와 child failure를 Debug·ReleaseFast에서 검증한다. CLI pin/revalidation, predecessor composition과 live workflow는 후속 범위다.)
- session-host current manifest pathname composition 집중 gate(macOS): `zig build test-session-host-release-adapter-github-current-manifest-input` (canonical basename의 absolute caller pathname을 no-follow regular fd에서 한 번만 bounded read하고, owned bytes/computed digest를 descriptor-owned 0700 work-directory의 0400·link-count-1 canonical leaf로 materialize한 뒤 current manifest attestation까지 move-only owner 하나에 결속한다. 원본 read 뒤 mutation과 attestor가 보는 private path의 격리, basename/symlink/non-regular/empty/oversize/destination/materialization/attestation 실패, residue 0, copied/pre-owned owner와 allocation unwind를 Debug·ReleaseFast 실제 filesystem에서 검증한다. local DMG/frozen executable·Apple product 관측, summary/executable/workflow 배선과 frozen U5 E2E는 후속 범위다.)
- session-host release adapter 계약 집중 gate: `zig build test-session-host-release-adapter-contract` (닫힌 command 합집합과 caller가 absent leaf로 지정하는 canonical absolute output/workspace, 모든 pathname의 exact·component-boundary ancestor/descendant alias 거부, phase별 exact option, `ohah/maru`, canonical `v<major>.<minor>.<patch>`, `Maru-<version>-session-host-release.json`, `release` protected environment, summary schema 및 observation JSON 입력 금지를 Debug·ReleaseFast에서 검증한다. allocation-free OS-neutral parser gate는 canonical 절대경로·alias 금지만 검증하며 실제 leaf absence·생성·cleanup은 filesystem owner gate가 소유한다. GitHub API·codesign·DMG를 실행하는 adapter executable이나 workflow 배선 완료를 뜻하지 않는다.)
- upgrade-B profile timing artifact 집중 gate: `zig build test-session-host-release-adapter-profile-upgrade-timing-artifact` (protected context와 성공 execution의 timing만 canonical private artifact로 투영하고 owner 인계 전 publication 실패와 인계 뒤 audit/reopen/cleanup을 Debug·ReleaseFast actual filesystem에서 검증한다. harness-owned `std.testing.tmpDir`만 사용하며 실제 앱 session-host 상태나 GitHub credential/release는 건드리지 않는다.)
- GitHub-issued live timing record 집중 gate: `zig build test-session-host-release-adapter-live-timing-record` (16 KiB 이하 canonical `maru.session-host-release-live-timing.v1` bytes의 exact run/source/job/step identity와 strict RFC 3339 offset·fraction을 독립적으로 epoch millisecond로 환산해 `duration_ms`와 교차검증한다. Debug·ReleaseFast에서 malformed calendar·ordering·duration·JSON·owner/seal·allocation 실패를 닫으며 이미 캡처된 bytes만 해석하므로 GitHub API·artifact provenance·실제 앱 session-host 상태는 건드리거나 증명하지 않는다.)
- GitHub-issued live timing artifact 출처 집중 gate: `zig build test-session-host-release-adapter-live-timing-artifact` (Actions artifact metadata의 exact repository/run/source/name/ID/URL/SHA-256과 single-entry stored/deflate ZIP의 bounded header·descriptor·CRC를 교차검증하고 내부 timing record의 run attempt를 current attempt에 결속한다. Debug·ReleaseFast synthetic response/archive만 사용하므로 token·filesystem·실제 GitHub API·signed 앱 session-host 상태를 건드리거나 증명하지 않는다.)
- GitHub-issued live timing transport 집중 gate(macOS): `zig build test-session-host-release-adapter-live-timing-transport` (checkout 전에 고정한 GitHub CLI의 exact metadata→selected archive GET, 두 child 전후 revalidation, clean token environment와 stdout→held 0600 archive direct write를 검증한다. Debug·ReleaseFast actual process·private APFS에서 short/oversize/nonzero/timeout과 성공·실패 residue 0을 닫지만 synthetic local child를 쓰므로 실제 GitHub network·protected tag 표본이나 U5 성공을 증명하지 않는다.)
- protected-run live timing verifier 집중 gate(macOS): `zig build test-session-host-release-adapter-live-timing-verifier` (closed command, protected context와 github-hosted macOS ARM64 runner, checkout-before-pinned `gh`, bounded token copy와 shared deadline을 하나의 zero-output 제품 경계로 결속한다. Debug·ReleaseFast unit과 fresh-process fake-`gh`/private APFS 성공·token 누락을 검증하고 `check-session-host-release-workflow`가 read-only job의 needs·permission·order·closed argv를 고정한다. 실제 GitHub network 표본은 병합 뒤 protected `v*` tag run에서만 생기며 final release verdict나 U5 완료를 뜻하지 않는다.)
- current immutable GitHub Release metadata 집중 gate: `zig build test-session-host-release-adapter-remote-release-metadata` (current protected context와 complete 64 KiB 이하 Release JSON을 결속하고 published immutable lifecycle과 exact DMG/frozen host/evidence candidate/manifest asset set을 canonical role 순서의 move-only owner로 만든다. Debug·ReleaseFast에서 배열 순서 독립성, baseline/upgrade 후보, 2 GiB 미만 공통 asset cap, lifecycle/context/set/URL/digest/type drift, JSON extension 허용과 duplicate/trailing/size 거부, copied/pre-owned/aliased owner와 allocation unwind를 검증한다. credential·network·filesystem을 열지 않으므로 실제 GitHub Release나 evidence profile, final verdict를 증명하지 않는다.)
- current immutable GitHub Release 전후 fence 집중 gate: `zig build test-session-host-release-adapter-remote-release-fence` (같은 current-tag endpoint를 하나의 final-address deadline과 checkout 전 pinned CLI로 두 번 읽고 각 child 전후 CLI identity 및 canonical release/네 asset snapshot의 exact 불변성을 검증한다. Debug·ReleaseFast에서 exact argv/environment, 배열 순서 독립성, lifecycle/context/release/asset/CLI drift, timeout·owner·alias와 양쪽 allocation unwind를 닫는다. injected child만 사용하므로 실제 GitHub network latency나 live Release 성공을 실측하지 않고 실제 앱 session-host 상태도 건드리지 않는다.)
- current immutable GitHub Release exact-ID private asset download 집중 gate: `zig build test-session-host-release-adapter-remote-release-assets` (begun metadata fence의 canonical 네 asset ID를 pinned `gh api` exact command로 role 순서대로 내려받고, shared deadline fresh remaining·CLI/fence pre/post revalidation·exact size/SHA·private 0400 held inode·failure cleanup retry를 Debug·ReleaseFast injected child와 actual clean-environment process/filesystem에서 검증한다. 이 gate는 attestation/evidence semantic, after fence, actual GitHub network 실측을 대신하지 않는다.)
- downloaded Release canonical semantic 집중 gate: `zig build test-session-host-release-adapter-remote-release-semantics` (begun snapshot의 manifest/evidence exact size·SHA-256에 canonical bytes를 결속하고 protected context, release, 3-asset, profile/evidence/predecessor 의미를 credential-free owner에서 Debug·ReleaseFast로 검증한다. filesystem·network·attestation·final fence는 상위 transaction 범위다.)
- downloaded Release held semantic files 집중 gate: `zig build test-session-host-release-adapter-remote-release-semantic-files` (exact-ID `Assets`의 held manifest/evidence descriptor를 bounded exact read·EOF·pre/post revalidation하고 begun fence metadata owner와 credential-free semantic owner에 결속한다. Debug·ReleaseFast actual private filesystem에서 file/fence drift, cap·alias·allocation unwind·FD/residue 0을 검증하며 network·attestation·final fence는 상위 transaction 범위다.)
- downloaded Release attested observation 집중 gate: `zig build test-session-host-release-adapter-remote-release-observation` (begun fence와 exact-ID held `Assets`를 하나의 shared deadline 아래 canonical 네 GitHub attestation→held manifest/evidence semantic binding→final metadata fence 순서로 조립한다. Debug·ReleaseFast에서 exact role/argv/environment/fresh budget, partial receipt 역순 해제, semantic·last-fence·최종 deadline 실패의 publication 0, copied/pre-owned/aliased owner와 성공 graph 재검증을 닫는다. injected verifier/fence를 사용하므로 actual GitHub network latency나 signed N-1→current U5 제품 완료를 대신하지 않는다.)
- remote timing/Release final verdict 집중 gate: `zig build test-session-host-release-adapter-remote-release-verdict` (current protected Context, GitHub-issued timing provenance와 completed remote Release observation의 repository/run/attempt/source 및 전체 하위 graph를 exact 결속하고 evidence semantic만 profile 권위로 사용한다. Debug·ReleaseFast에서 baseline/upgrade, identity drift, copied/pre-owned/aliased owner와 publication 이후 revocation을 닫지만 filesystem·credential·network·pass-record publication이나 signed N-1→current U5 제품 E2E는 수행하지 않는다.)
- profile-aware authored attestation selector 집중 gate: `zig build test-session-host-release-adapter-profile-authored-attestation-selector` (credential을 열기 전에 fixed pathname superset을 final-address owner storage로 복사·seal하고, retained preparation과 upgrade timing을 fresh reopen해 baseline 2개/upgrade 3개 subject projection을 고른다. Debug·ReleaseFast actual filesystem에서 profile↔evidence↔manifest predecessor 결속, timing absent/present, path graph, copied owner, caller buffer·environment·subject drift와 allocation fail-index unwind를 검증하며 GitHub OIDC/network나 실제 앱 session-host 상태는 건드리지 않는다.)
- profile-aware authored selector fresh-process projection도 같은 gate가 검증한다. 설치되는 `maru-session-host-release-authored-selector`가 current protected context와 profile environment만 읽고 다섯 fixed pathname option에서 일곱 canonical output scalar만 내보내는지, argument ambiguity·control-byte injection·profile drift·allocation failure의 stdout 0과 실제 child 20회/profile median·p95·max, stderr·FD·residue 0을 Debug·ReleaseFast에서 확인한다. GitHub credential·network·bundle·checkpoint는 아직 열지 않는다.
- profile-aware authored payload action fan-out 집중 gate: `zig build test-session-host-release-profile-authored-payload-action` (selector의 일곱 scalar 전체를 filesystem·profile environment·credential 없이 먼저 교차검증하고 baseline evidence+manifest 2회 또는 upgrade evidence+manifest+timing 3회의 기존 single-subject action만 여는지 검사한다. 실제 scalar negative matrix와 action source 순서·금지 입력을 함께 검증하며 GitHub OIDC/network, final bundle fence, checkpoint, live workflow 배선과 실제 앱 session-host 상태는 건드리지 않는다.)
- profile-aware authored bundle final-fence 집중 gate: `zig build test-session-host-release-adapter-profile-authored-attestation-fence` (fresh selector가 다시 연 exact 2/3 subject와 별도 local bundle을 final-address owner로 잡고, checkout 전에 SHA-256으로 고정한 verifier를 통해 evidence→manifest→optional timing 순서로 token-free bundle 검증한 뒤에만 세 bundle path를 출력한다. Debug·ReleaseFast actual private APFS와 fresh process 20회/profile에서 exact child call marker 2/3개, stdout/stderr, invalid tuple의 child 0, parent FD delta와 residue 0, total median·p95·max를 검증한다. synthetic verifier만 사용하므로 GitHub OIDC/network latency, `actions/attest` bundle 생성, checkpoint/live workflow와 실제 앱 session-host 상태는 포함하지 않는다.)
- session-host release adapter 파일 권위 집중 gate(macOS): `zig build test-session-host-release-adapter-files` (absolute path의 모든 component를 `openat(O_NOFOLLOW)`로 순회하고 최종 fd에서 regular/type·bounded bytes·SHA-256·device/inode identity를 만든다. final/intermediate symlink, directory, oversize, input hardlink alias를 거부한다. summary owned publication은 0600 `O_RDWR` temp의 complete write·fsync 뒤 같은 fd에서 size/SHA를 만들고 `RENAME_EXCL`+parent fsync+final inode 재검증 뒤 held file/parent fd를 move-only owner로 반환한다. 기존 void publication은 이 경계를 닫아 durable output만 남기는 wrapper이며 predecessor work-dir은 absent leaf에만 0700으로 만든다. Debug·ReleaseFast 실제 filesystem 6개 테스트이며 evidence/manifest 조립, GitHub API·codesign·DMG 의미 검증이나 완성된 adapter executable을 뜻하지 않는다.)
- session-host pre-draft candidate attestation 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-attestation` (trusted tag context에서 canonical DMG/frozen basename을 유도하고 두 no-follow held file의 identity·size·SHA를 exact GitHub artifact attestation과 같은 absolute deadline 아래 결속한다. draft/release ID 입력 0, CLI와 file pre/post revalidation, canonical DMG→frozen 순서, final publication deadline, copied/pre-owned owner, pathname·subject·context drift와 partial observation/OOM unwind를 Debug·ReleaseFast actual filesystem+injected attestor로 검증한다. draft 생성, Apple product 판정, evidence/manifest authoring과 workflow/U5 E2E는 후속 범위다.)
- session-host predecessor manifest download 집중 gate(macOS): `zig build test-session-host-release-adapter-github-manifest-download` (verified predecessor tag/SHA에서 exact manifest download argv와 supplied-buffer digest를 고정하고, executable `fetchUntil`이 pinned CLI owner와 모든 borrowed/mutable input의 메모리 disjoint를 먼저 검증한 뒤 하나의 final-address deadline을 pinned CLI 재검증 전후와 `Observed` publication 직전에 확인해 fresh remaining만 child에 전달하는지 검증한다. malformed preflight·alias·중간·최종 만료의 CLI/child/publication 0과 product wrapper compile을 Debug·ReleaseFast에서 고정하며, manifest materialization·attestation·전체 orchestration 완료를 뜻하지 않는다.)
- session-host predecessor manifest input composition 집중 gate(macOS): `zig build test-session-host-release-adapter-github-predecessor-manifest-input` (authenticated current B에서 predecessor expectation을 유도하고 exact `predecessor-manifest` workspace child에서 download→descriptor materialize→canonical A cross-bind→artifact attestation을 하나의 shared deadline/pinned CLI로 실행한다. historical protected-tag 값을 합성하지 않고 B exact A endorsement와 A artifact provenance를 결속하며 current publication의 protected-tag admission은 유지한다. final-address owner/caller-buffer reuse, current/A drift, 단계별 실패 cleanup residue 0과 product wrapper compile을 Debug·ReleaseFast actual filesystem에서 검증하며 predecessor assets·전체 orchestration 완료를 뜻하지 않는다.)
- session-host pre-publish workspace owner 집중 gate(macOS): `zig build test-session-host-release-adapter-pre-publish-workspace` (caller-owned absolute absent root를 no-follow parent 아래 0700으로 만들고 held parent/root device·inode에서 exact `current-manifest`·`predecessor-manifest`·`predecessor-assets`·`dmg`·`current-assets` absent child pathname만 유도한다. copied/pre-owned owner, parent/root replacement, occupied child, 초기화/empty-root cleanup 실패 시 durable removal까지 retry 권위를 보존하는지 Debug·ReleaseFast actual filesystem에서 검증한다. 이 gate는 child composition과 전체 phase orchestration·workflow wiring 완료를 뜻하지 않는다.)
- session-host pre-publish phase transaction 집중 gate: `zig build test-session-host-release-adapter-pre-publish-phase` (validated token 뒤 failure-pristine deadline과 workspace를 exact-once 생성하고, 닫힌 leaf 순서, deadline start 뒤 실패하면서 retry 권위를 남긴 attempted owner까지 fail-index별 역순 cleanup, observation setup 실패와 private cleanup 실패의 terminal observation cleanup, cleanup 실패 시 summary publication 0, private cleanup 뒤 final deadline 검증·deadline cleanup·summary publish·terminal observation cleanup 순서를 Debug·ReleaseFast에서 검증한다. leaf 의미 검증과 production adapter 타입 배선·workflow/U5 E2E는 각 별도 gate가 소유한다.)
- session-host pre-publish product execution 집중 gate(macOS): `zig build test-session-host-release-adapter-pre-publish-product` (caller-owned final-address `Execution`이 bootstrap의 exact pre-publish command/context/pinned CLI, validated token, shared deadline, private workspace와 기존 production leaf 타입을 transaction에 직접 배선하고 private cleanup 뒤 자체 소유 final deadline을 검증한다. result/bootstrap/token/context/command/buffer/Apple storage alias를 외부 동작 전에 거부하고 foreign/expired deadline의 publication 0, invalid/copied/pre-owned input의 side effect 0, ordinary failure의 empty state, cleanup 실패의 retry authority 보존을 Debug·ReleaseFast에서 검증하며 실제 GitHub/Apple 성공은 workflow/U5 E2E가 소유한다.)
- session-host frozen executable pathname 권위 집중 gate(macOS): `zig build test-session-host-release-adapter-frozen-executable-authority` (`release_adapter_files.PinnedExecutableFile`이 executable regular file을 no-follow fd와 final-address owner로 보존하고 manifest expected size/SHA-256을 64 KiB stack-buffer streaming hash로 결속한다. pin 전후와 후속 revalidation의 pathname hash·reopened/held fd identity/type/mode/link-count/size/time/digest, copied/pre-owned owner, relative/symlink/directory/non-executable, zero/cap/size/digest mismatch, pathname 교체와 in-place mutation을 Debug·ReleaseFast actual filesystem에서 검증한다. DMG 내부 executable·Apple product·current manifest 조립과 workflow/U5 E2E는 후속 범위다.)
- session-host current local product composition 집중 gate(macOS): `zig build test-session-host-release-adapter-github-current-product` (authenticated `CurrentManifestInput`의 exact DMG/frozen asset name·size·SHA와 version만 빌려 frozen executable no-follow pin→첫 revalidation→DMG/Apple observation→두 번째 revalidation→DMG 내부 SHA↔frozen SHA와 manifest signing↔Apple observation 대조 순서를 고정한다. 공통 release asset cap SSOT, absolute basename/path alias, unauthenticated/copied/pre-owned owner, asset/cap/signing/digest mismatch, observer failure 중 frozen mutation, cleanup/allocation unwind를 Debug·ReleaseFast actual frozen filesystem+injected DMG observer로 검증한다. 실제 hdiutil/Apple command와 mount residue는 기존 DMG authority gate가 소유하며 compatibility/evidence/asset attestation/final observation, summary/executable/workflow 배선과 frozen U5 E2E는 후속 범위다.)
- session-host current evidence provenance composition 집중 gate(macOS): `zig build test-session-host-release-adapter-github-current-evidence` (move-only authenticated current B/predecessor A manifest와 evidence summary pathname만 받아 summary asset basename·size·SHA, manifest evidence 필드, B↔A predecessor와 A asset digest를 교차검증하고 B에서 current identity·candidate·test UUID·signer expectation을 유도해 canonical `upgrade_b` evidence에 bind한다. caller identity scalar 0, no-follow bounded read, manifest-summary inode alias, copied/pre-owned owner, A/B·candidate·predecessor·signer·UUID·summary drift, malformed bytes와 allocation unwind publication 0을 Debug·ReleaseFast actual filesystem에서 검증한다. summary artifact attestation, compatibility·세 current asset attestation, final observation, workflow/U5 E2E는 후속 범위다.)
- session-host current asset private-file composition 집중 gate(macOS): `zig build test-session-host-release-adapter-github-current-asset-files` (authenticated current B manifest, move-only current product/evidence와 DMG/frozen pathname만 받아 manifest의 exact three-role name·size·SHA를 유도하고 source 네 inode distinct, held frozen 재검증과 DMG no-follow streaming read, owned evidence bytes를 absent 0700 directory의 exact-name 0400·link-count-1 private leaves로 complete copy·sync한다. fixed storage만 써 large asset heap copy 없이 source/destination digest와 pre/post fingerprint, path/role/alias/mutation/collision, copied/pre-owned owner, I/O failure의 publication 0과 cleanup retry를 Debug·ReleaseFast actual filesystem에서 검증한다. GitHub attestation, compatibility, final observation, workflow/U5 E2E는 후속 범위다.)
- session-host bounded 외부 명령 집중 gate(macOS): `zig build test-session-host-bounded-process` (일반 release adapter와 frozen compatibility가 공유하는 `macos_spawn.spawnGrouped`의 `SETPGROUP`/held-directory file-action 경계의 absolute diagnostic argv, stdin `/dev/null`, stdout-only/merged exact cap, exit 0+EOF, monotonic deadline, child process-group SIGKILL과 direct-child reap, 명시하지 않은 FD의 전량 폐쇄를 검증한다. macOS 생성 실패는 `SpawnFailed`, 실제 exit 126은 observation에 그대로 남으며 FD 고정 매핑·낮은 limit 위의 높은 FD·닫힌 stdio·fd 3 alias·준비 실패 cleanup을 포함한 38개를 두 모드로 검사한다. 계약은 [bounded process 실행 경계](session-host-bounded-process.md)가 소유한다. explicit held-directory API는 caller directory fd를 child cwd vnode로 고정하고 exact `./leaf` read/exec, pathname ancestor 교체 저항, regular/stdio/closed fd 사전 거부, parent `FD_CLOEXEC`·identity·ownership 불변과 sibling ambient fd 비상속을 Debug·ReleaseFast 실제 process로 검증한다. 기존 upgrade codesign도 같은 일반 경계를 재사용한다. 이 gate는 `CurrentAssetFiles` attestation composition이나 GitHub/codesign/DMG 결과의 의미 해석·workflow 배선 완료를 뜻하지 않는다.)
- session-host current asset artifact-attestation composition 집중 gate(macOS): `zig build test-session-host-release-adapter-github-current-asset-attestation` (authenticated current B manifest와 final-address `CurrentAssetFiles`만 권위 입력으로 받아 exact three-role asset을 canonical role 순서로 검증한다. checkout 전 pinned CLI를 각 command 직전에 재검증하고, 하나의 absolute deadline 아래 held directory fd를 child cwd로 고정해 `gh attestation verify ./<exact-name>`만 실행한다. 세 leaf의 identity/mode/link-count/size/SHA를 command 전후 재검증하고 기존 certificate/context/run/subject semantic verifier로 결속하며, copied owner, role/context/subject·CLI·filesystem drift, timeout/child/OOM 실패의 publication 0과 partial observation cleanup을 Debug·ReleaseFast에서 검증한다. release verify/verify-asset, final observation과 workflow/U5 E2E는 후속 범위다.)
- session-host current frozen compatibility observation 집중 gate(macOS): `zig build test-session-host-release-adapter-github-current-compatibility` (authenticated current B manifest와 move-only current product에서 frozen executable SHA와 held parent-directory fingerprint를 유도하고 exact frozen pathname의 clean-environment hidden probe가 출력한 canonical bounded compatibility JSON을 protocol/screen/handoff/app-host ABI와 manifest에 결속한다. actual separate process와 injected probe로 실행 구간 pathname replacement·복원의 directory ctime 탐지, exact argv, duplicate/unknown/missing/trailing·noncanonical/range 거부, pre/post frozen identity·digest revalidation, copied/pre-owned owner, mutation·timeout·child failure publication 0을 Debug·ReleaseFast에서 검증한다. final observation, release verify/verify-asset, workflow/U5 E2E는 후속 범위다.)
- session-host current final manifest observation 집중 gate(macOS): `zig build test-session-host-release-adapter-github-current-observation` (authenticated current B/predecessor A와 predecessor release/assets, move-only current product/evidence/private asset files/asset attestations/compatibility만 받아 repository/release/source/build, manifest·asset attestation, frozen SHA·Apple signing, evidence와 predecessor publication을 caller scalar 없이 유도한다. held frozen fd와 held private directory/세 leaf를 final 조립 직전에 다시 검증하고 모든 owner/context를 교차결속한 뒤 canonical current/predecessor bytes로 `release_manifest.parseAndValidateObservation`을 통과한 strict `Parsed`만 final-address move-only owner로 게시한다. copied/pre-owned/stale owner, output/input storage alias, A/B·role/context/predecessor/executable/evidence drift, validator rejection과 allocation unwind publication 0을 Debug·ReleaseFast에서 검증한다. workflow command ordering, draft redownload/publish와 signed frozen U5 E2E는 후속 범위다.)
- session-host release validation audit summary encoding 집중 gate(macOS): `zig build test-session-host-release-adapter-summary` (`pre-publish`는 final-address `CurrentObservation` B, `verify-predecessor`는 authenticated role-A manifest+revalidated published asset owner만 받고 caller phase/성공/digest/identity scalar 0으로 `maru.session-host-release-validation.v1` canonical JSON을 만든다. exact `schema→phase→result→manifest_sha256→manifest_size→manifest` key/LF, nested strict manifest, role-phase binding, digest/size round-trip, owner/attestation/download/source drift, duplicate/unknown/missing/type/cap/trailing/noncanonical 변조와 allocation unwind를 Debug·ReleaseFast로 검증한다. output pathname의 exclusive atomic publish, adapter executable, workflow/GitHub publish는 후속 범위다.)
- session-host verify-predecessor phase transaction 집중 gate(macOS): `zig build test-session-host-release-adapter-verify-predecessor-phase` (failure-pristine deadline→workspace→published role-A manifest→immutable assets→summary bytes 준비→private owner 역순 cleanup→live deadline 최종 검증·cleanup→exclusive publication의 닫힌 순서, shared deadline identity, 실패하면서 retry 권위를 남긴 attempted owner를 포함한 단계별 reverse cleanup과 후속 호출 0, cleanup failure와 deadline 만료의 publication 0, retry authority 및 prepared bytes 해제를 Debug·ReleaseFast에서 검증한다. leaf 의미 검증, production executable/workflow와 frozen U5 E2E는 후속 범위다.)
- session-host verify-predecessor production execution 집중 gate(macOS): `zig build test-session-host-release-adapter-verify-predecessor-product` (bootstrap의 exact verify command/context/pinned CLI, validated token과 caller-owned disjoint buffers를 phase transaction의 production published-A manifest·immutable assets·prepared summary leaf에 연결하고 private cleanup 뒤 owned live deadline을 최종 검증한다. result/bootstrap/token/context/command/buffer alias를 외부 동작 전에 거부하고 invalid/copied/pre-owned owner의 side effect 0, foreign/expired deadline의 publication 0, success/ordinary failure empty state, cleanup failure retry authority와 sensitive borrow scrubbing을 Debug·ReleaseFast에서 검증한다. 실제 GitHub child 성공과 workflow/U5 E2E는 별도 gate가 소유한다.)
- session-host release validator executable 집중 gate(macOS): `zig build test-session-host-release-validator-executable` (bootstrap→exact GH_TOKEN→closed command dispatch, pre-publish/verify-predecessor/candidate/profile-stage3 exact-one product 호출, profile command도 bootstrap 성공 뒤에만 token을 읽는 순서, 20분 compile-time phase budget, component-cap 고정 disjoint storage, phase 교환·fallback 0, product failure 전파와 production executable compile을 Debug·ReleaseFast에서 검증한다. 실제 GitHub/Apple child와 release workflow/U5 E2E는 후속 범위다.)
- session-host release validation summary publication 집중 gate(macOS): `zig build test-session-host-release-adapter-summary-publication` (production entrypoint가 `CurrentObservation` B 또는 authenticated predecessor A+held assets와 absolute absent output pathname만 받아 canonical encoding 뒤 기존 `publishSummaryExclusive`를 exact once 호출한다. caller summary/phase/success/digest/manifest scalar 0, encode 실패 publication 0, publish 실패 전파, actual filesystem exact bytes·0600·기존 destination 보존, output lifetime과 allocation unwind를 Debug·ReleaseFast에서 검증한다. 하위 file adapter의 전체 fault matrix, CLI parsing/orchestration, workflow/GitHub publish는 후속 범위다.)
- session-host Apple 제품 관측 집중 gate: `zig build test-session-host-release-adapter-apple-product` (frozen executable SHA에 bounded codesign detail/designated requirement, plist JSON, lipo output과 strict signature·app/DMG staple·DMG Gatekeeper 성공 receipt를 결속해 manifest `Signing`을 직접 만든다. identifier/team exact-one, `product_identity.bundle_id`·`bundle_version`, Apple team requirement digest, release version, exact `arm64 x86_64`, malformed/duplicate/mismatch/cap과 allocation fail-index unwind를 Debug·ReleaseFast에서 검증한다. 실제 command argv 실행, DMG no-follow extraction과 receipt 진위는 후속 executable 배선 범위이므로 이 gate만으로 제품 provenance 완료를 주장하지 않는다.)
- session-host Apple command transport 집중 gate(macOS): `zig build test-session-host-release-adapter-apple-transport` (closed command vocabulary가 system `plutil`/`codesign`/`lipo`/`xcrun stapler`/`spctl`의 exact executable·argv를 만들고 empty child environment, bounded capture 또는 exit-0 receipt, timeout·process-group kill/reap과 all-or-nothing `Captures` 조립을 Debug·ReleaseFast에서 검증한다. 입력 pathname의 no-follow authority와 DMG mount/extraction은 후속 gate다.)
- same-PID exec 다중 연결 fresh-process 회귀 gate(macOS): `zig build test-session-host-upgrade-multifd-fresh`. canonical GUI 연결을 둔 채 ephemeral inventory 연결을 열고 닫은 뒤 제품 session-host로 같은 PID exec, 동일 host identity 재접속, upgrade epoch 증가를 검증한다. 이 테스트는 daemon namespace와 exec 전역 상태를 소유하므로 큰 aggregate에서는 명시적으로 skip하고 이 exact 1-test artifact에서만 실행한다.
- macOS Swift/Zig app host ABI static library 빌드: `mise run macos-app-host-abi-lib` (Swift host가 링크할 Zig exported C ABI static library를 `zig-out/lib/`에 만든다. 이 명령 자체는 앱을 실행하지 않는다)
- macOS Swift app host type-check: `mise run macos-app-host-swift-check` (`MaruAppHost.swift`가 `app_host_abi.h`를 import하고 AppKit 타입을 type-check할 수 있는지 확인한다)
- macOS app 단일 writer 제품 스모크: `mise run macos-app-instance-lease-smoke` (격리한 user home에서 첫 앱이 lease 뒤 명시적 keep-alive config bootstrap까지 끝내고 AppKit 이전 barrier에 서는지, 제한적 umask에서도 lock mode가 `0600`인지 확인한다. 실행파일을 직접 두 번 띄워 두 번째 프로세스가 config bootstrap 전에 `second instance unsupported`와 exit 2로 거부되고 config/workspace/cache sentinel을 바꾸지 않으며 첫 프로세스는 계속 살아 있는지, 첫 프로세스를 `SIGKILL`한 뒤 새 프로세스가 같은 `workspace.v1.lock`을 다시 획득하고 bootstrap하는지 검증한다)
- 영속 세션 호스트 G2 config override 보존 집중 gate: `zig build test-session-host-config-override-retention` (Debug·ReleaseFast에서 앱 전역 bootstrap owner 4개 계약, stale Window 전체 Reset·row Reset/Backspace no-op·atomic replace 실패 제품 경로 3개와 source-order/단일-owner boundary 1개를 exact-count로 검증한다. 실제 fresh-process lease/loser mutation 0은 위 `macos-app-instance-lease-smoke`가 별도로 담당한다.)
- macOS Mermaid 격리 helper 빌드: `mise run macos-mermaid-helper-build` (`zig-out/MaruMermaidRenderer.app`을 App Sandbox로 서명하며 parent/helper 모두 Zig `mermaid_protocol.zig` wire v2 codec ABI를 링크한다)
- macOS Mermaid helper lifecycle smoke: `mise run macos-mermaid-helper-smoke` (실제 별도 helper process로 strict Mermaid SVG·sanitize, Hello/HelloAck, duplicate/result-flood 거부, cold 5초/warm 2초 deadline과 3회 hang kill/restart failure latch·exact termination ACK, stdin 미소비 max request의 bounded 종료, stdout/stderr EOF 1회 종료, executor deadline 지연 시 physical spawn 0, A→B→A path ABA에서 actual PID mismatch와 capability frame/Result commit 0, running=nil 종료 barrier 뒤 late callback/control 0, 100개 요청 bounded admission을 검증하고 `zig-out/maru-macos-mermaid-helper-smoke/mermaid-helper.summary.json`을 남긴다)
- 웹 OSR sidecar(opt-in, CEF 는 프로젝트 규칙 예외 ⑤): `mise run web-sidecar-sdk`(고정한 CEF 156.0.35 minimal 을 받아 sha256 확인 뒤 `~/Library/Caches/maru/cef` 에 푼다 — `MARU_CEF_ARCHIVE` 로 이미 받은 파일을 줄 수 있다), `mise run web-sidecar`(`zig-out/web-sidecar/` 에 `maru-web-host`·`maru-web-helper`·판정자·프레임워크 실제 파일 복제, 그리고 설치물 `zig-out/maru-chromium/` — W7a2 부터 스모크가 이것으로 가짜 brew keg 를 만든다), `zig build test-macos-app-entitlements-check`(W7a1 — 릴리스 서명 뒤의 Maru.app entitlements 검사를 가짜 번들 다섯 경우로 시험, `test-macos-only` 에 붙음), `zig build test-web-sidecar-dist-macho`(W7b — `web-sidecar-dist` 마지막 단계 `tools/web-sidecar-dist-macho.sh` 가 dylib·프레임워크 ID 를 `@rpath` 로 바꾸고 재서명·확인하는지를 가짜 설치물과 zig 로 만든 x86_64 실행 파일 스물다섯 경우로 시험 — 서명 없는 host·helper 에 서명을 붙이는 경우와 머리 여유가 모자라 멈추는 경우 포함, 빌드 스텝이 zig 경로를 인자로 준다, `test-macos-only` 에 붙음). `maru-chromium` formula 원본은 `packaging/homebrew/maru-chromium.rb` — 로컬 설치 시험은 `brew tap-new --no-git <이름>` 으로 로컬 tap 을 만들고 `url` 을 `git archive` 묶음의 `file://` 로, `sha256` 을 그 묶음의 해시로 바꿔 `brew install --build-from-source <tap>/maru-chromium` — **tap 이름으로만**(파일 경로로 설치하면 Homebrew 가 `preserve_rpath` 를 못 읽어 CEF 를 고쳐 쓰다 프레임워크 서명이 깨진다, 같은 이름의 tap 이 둘이면 relocation 이 멈춘다) (끝나면 `brew uninstall`·`brew untap` — 빌드 의존 zig 와 그 의존(llvm@21·lld@21·zstd 등)이 함께 깔리고, 다른 formula 가 쓰지 않으면 `brew uninstall` 이 함께 지운다), `zig build web-sidecar-dist -Dcef-sdk=<경로>`(W7a1 — `maru-chromium` formula 가 `libexec` 에 둘 설치물을 `zig-out/maru-chromium/` 에: host·helper·프레임워크·`licenses/`(CEF·Chromium)·`maru-chromium.json` manifest, 판정자 제외 — `zig-out/web-sidecar/maru-web-judge "$PWD/zig-out/maru-chromium" <빈 0700 디렉터리의 절대 경로>` 로 설치물 그대로 판정, host 는 프로필 경로가 절대여야 받는다), `mise run web-sidecar-judge`(실제 host 로 254 판정 — W1b: handshake·다른 제어 채널 버전의 hello 에 제 버전 `hello_ack` 와 exit 18(W7a1)·helper 전부 `sandbox_check` 1·shutdown 뒤 stdout frame 만·exit 0·부모 SIGKILL 뒤 소멸(손자가 명령 pipe 를 쥐어도), W1c: 로컬 HTTP 서버 페이지로 브라우저 셋 생성·이동 대상·숨김 수신(`visibilityState`)·크기·파괴·중복·렌더러 샌드박스·팝업(`javascript:` 이동 포함)·인쇄·제어 문자 제목·제목 범람·같은 프로필 재실행·프로필 0700/백업 제외(`tmutil isexcluded`)·남이 읽는 프로필 거절·재시작 뒤 쿠키·shutdown 닫힘·뒤로/앞으로와 주소·탐색 상태 알림(W3b)·CPU 경로 거부(D9), W2: maru 역할로 픽셀 링을 받아 찢어짐 0·쥔 장 안정·초당 새 프레임·숨김 정지·크기 변경 세대 전환·제3자 pid 거절·OOL 메모리 폭탄·너무 큰 메시지·대기열 포화 뒤 회복(애니메이션·정적 페이지)·받는 port 교체 뒤 재알림·이름 소멸, W4: `/input` 페이지에 클릭·더블클릭·타이핑·Ctrl chord·IME 조합과 사각형·확정·취소·마침·편집 명령(되돌리기·다시 하기)·blur·우클릭(메뉴 창 0)·가운데 클릭·끌기 선택·커서·leave·휠·없는 브라우저 입력·둘째 브라우저로 새지 않음, `/keys` 페이지에 특수 키 규칙(Backspace·←·Tab 은 raw_down 만, Enter 는 char)·조합 없는 취소가 선택을 지우는 Chromium 사실, W5a: `js_dialog` 로 묻는 alert·confirm·prompt(한글 여러 줄 답)와 취소·묻는 동안 host 창 0·떠 있을 때 이동하면 `dialog_closed` 와 늦은 답 무시·떠나기 확인(머무르기 뒤 응답·떠나기)·둘째부터 억제 청하기와 억제(스스로 새로고침해도 이어짐)·출처(사용자 정보·`data:`·255 바이트 넘는 호스트는 빈 출처)·`file_dialog` 파일 하나·여러 개·폴더(안의 파일로)·취소, W5b: `permission_request` 로 묻는 알림 허용·MIDI 차단·글꼴 닫기(다시 묻는다)·묻는 동안 이동하면 `dialog_closed`·위치 비트·카메라(장치가 없으면 요청 전 `NotFoundError`)와 그 뒤 helper 가 다시 뜨기를 되풀이하지 않음(샌드박스 밖은 실행 인자로 확인한 카메라 utility 하나)·host 를 끝내거나 SIGKILL 해도 그 utility·렌더러·GPU 가 남지 않음·화면 공유(미디어 — 기억하지 않는다)·페이지가 스스로 떠나면 미디어 요청 닫힘·못 물음 넷이면 묻지 않음(Chromium 실측)·host 를 다시 띄워도 허용·차단을 기억, W5b2: 위치 좌표(허용 전에 건 좌표가 페이지로·다시 청하면 기억 표시와 새 좌표·다른 출처는 표시 없음·같은 문서의 둘째 요청은 곧바로 같은 좌표·좌표 없이 허용은 오류 2·`watchPosition` 좌표 하나·차단 기억), W5c: 웹 알림 중계(허용한 출처의 `new Notification` 이 출처·여러 줄 본문으로 오고 누르면 `onclick`·누르지 않고 둔 옛 문서의 알림을 새 문서에서 눌러도 새 알림은 안 눌림·두 번 눌러도 한 번·미리 그린 문서·허용하지 않은 출처가 권한을 속여도 안 옴과 `maru` 전역 0(그 문서·`about:blank`·다른 사이트 iframe 과 그 안·sandbox·같은 출처 iframe)·포트만 다른 다른 출처 맨 위 문서 안의 허용한 출처 iframe 은 안 옴·CSP sandbox 로 불투명 출처가 된 문서는 안 옴·열 개를 띄워도 다섯·처음부터 알림 페이지인 첫 문서), W6a: `<select>` 팝업이 `popup_changed`(보임·사각형)와 따로 된 팝업 링(사각형 × scale)으로 오고 ↓·Enter·항목 클릭으로 값, Esc·바깥 클릭·바깥 휠·초점 잃기로 닫히며 다시 열면 새 링, 열린 채 배율이 바뀌거나 렌더러가 죽으면 닫힘, W6b: 툴팁 글이 `tooltip_changed` 로 오고(같은 요소 안 움직임은 한 번만·여러 줄 LF·나가거나 떠나면 빈 글 — 렌더러가 바빠도 곧바로·제어 문자와 5000 자는 정리·주소만 바뀌면 그대로·오류 페이지면 빈 글·새 문서면 빈 글 뒤 다시), W6c①: 우클릭하면 maru 역할로 `context_menu` 가 오고(빈 곳·링크·이미지·못 받은 이미지·입력 칸의 정보, 막힌 자리는 안 옴) 고른 명령이 실행되고(모두 선택·실행 취소/다시 실행·iframe·새로고침·뒤로) 복사 셋이 판정자 전용 이름의 클립보드에 쓰이며(`MARU_WEB_TEST_PASTEBOARD` — 사용자 클립보드는 그대로) 늦은 번호·할 수 없는 명령은 실행되지 않고 닫힘은 메뉴마다 한 번(4 KiB 넘는 선택은 글자 경계에서 잘림·렌더러가 죽어도 닫힘·떠 있는 채 닫아도 host 가 산다·누른 채 온 메뉴에 떼기를 먼저 보내도 — 왼쪽까지 누른 채여도 — 명령이 실행된다), W6d①: maru 역할로 `drag_data`·`drag_target` 을 보내 `/dnd` 페이지가 놓은 파일 이름·크기·내용을 읽고(끄는 동안은 0 개)·폴더 안 파일까지·글 두 조각이 이어 붙고·HTML·주소·글이 함께 닿고·조각은 그 enter 에만·나가면 dragleave 뒤 놓기 없음·enter 없는 놓기는 버림·이동 동작(16)이 `drag_operation` 으로 오고·받지 않는 곳에 놓으면 file:// 로 가되 옆 파일은 못 읽고·`javascript:` 는 실행되지 않고·렌더러가 죽어도·없는/닫힌 브라우저의 조각 뒤에도 host 가 산다, W6d②: 페이지 끌기가 `drag_out`(허용 동작·글·PNG 그림·잡은 자리)으로 오고·같은 페이지와 다른 탭에 `source` 로 놓으면 사용자 정의 형식까지 받고 보낸 요소는 dragend 이동·페이지 mouseup 없음·취소는 none·링크는 주소·제목·글·16 KiB 넘는 선택 글은 조각으로 이어 붙고·답 전에는 새 끌기가 안 되며 늦은 끝은 버림·끌기 중 브라우저가 닫혀도 산다, W6d③: 이미지 끌기는 파일 이름·크기만 싣고 끌기가 끝난 뒤 `drag_file_request` 로 청하면 내용(서버 바이트 그대로)과 끝이 오고·`Content-Disposition` 의 `../../evil.command` 는 Chromium 이 `_.._evil.png` 로·6 MiB 는 조각으로·32 MiB 넘으면 파일 없이 주소만·다음 끌기가 시작되면 앞 파일은 실패, W6e: 페이지가 연 새 탭은 창 없이 `open_tab` 주소만 — `target=_blank`·`window.open`(팝업 창도)·⌘⇧·⇧ 클릭은 앞, ⌘·가운데 클릭·메뉴 「새 탭에서 링크 열기」는 뒤, 지금 탭은 이동하지 않음·한 번 클릭에 `window.open` 10 번이어도 하나·Enter 도 사용자 입력·클릭 2.5 초 뒤 열기는 하나·되풀이해 여는 페이지에 포인터 이동·떼기·키 떼기·글자·Esc 는 새 탭을 주지 않고 키 누름은 하나 더·빈 팝업·`javascript:`·`data:` 와 입력 없이 연 것은 없음·`mailto:` 링크는 열 수 없음·메뉴 「새 창에서 링크 열기」는 새 창 자리로(W6h①)·http 이미지의 「새 탭에서 이미지 열기」는 뒤 탭, `data:` 이미지는 열 수 없음·페이지가 받은 놓기 뒤 만든 ⌘ 클릭은 지금 탭을 옮기지 않고 새 탭(놓은 그 주소라도 2 초 뒤면)·host 창과 팝업 주소 요청 0, W6f①: 판정자가 번호를 맡기면(`popup_reserve`) 팝업이 그 번호의 `popup_created` 로 이어져 `postMessage`·이름 창·`close`·maru 의 닫기·빈 팝업 `document.write`·팝업 안의 팝업이 되고 한 클릭에 하나·번호가 없으면 주소로·32 KiB 넘는 주소는 이어 받지 않음·maru 가 직접 쓴 번호는 팝업에 쓰지 않음·팝업이 열린 채 shutdown 은 exit 0, W6h②: 동영상·오디오 우클릭의 표지(연속 재생·제어 기능 상태와 바꿀 수 있음)·「연속 재생」이 맨 위의 그 오디오를 켜고 끄고 같은 출처 iframe·다른 사이트 iframe 의 그 오디오를 켬·불러오지 못한 오디오는 연속 재생·새 탭 꺼짐·`blob:` 동영상의 「모든 제어 기능 표시」·`blob:` 의 새 탭·복사는 실행 안 됨·새 탭(뒤)과 주소 복사·같은 주소 둘 중 우클릭한 것만(맨 위·같은 출처 iframe)·다른 사이트 iframe 의 같은 주소 둘은 그대로·500 px 스크롤한 페이지에서 보이는 그 요소·1.5 KB 주소의 같은 주소 둘 중 우클릭한 것만·메뉴가 떠 있는 동안 페이지가 켜도 보인 체크의 반대로·메뉴가 떠 있는 동안 해시가 바뀌어도·우클릭 뒤 같은 주소 둘의 자리가 바뀌어도 우클릭한 그 요소, W6j: 물어보고 닫기(`close_asking`)에 처리기 없는 페이지·사용자 동작 없는 페이지는 묻지 않고 닫힘·클릭으로 건 떠나기 확인은 `before_unload` 하나·머무르기면 닫히지 않고 페이지가 반응·다시 물어 떠나기면 닫힘·처리기가 멈추면 2 초 동안 질문도 닫힘도 없고 강제로 닫아도 처리기가 끝날 때까지 남지만 그동안 다른 명령을 받음·두 번 연달아 물어도 질문 하나·모르는 브라우저는 `unknown_browser`, W6m①: 제안 목록(`datalist_show`)이 칸을 누르면 `disabled`·빈 값을 뺀 전부(값·레이블·칸 사각형)·`pi`·`ow`(레이블) 부분 일치 거르기·일치 없음·빈 칸이면 닫힘·빈 칸 ↓ 는 전부·고른 번호(`datalist_pick`)의 값이 `input`·`change` 와 함께 들어가고 닫힘·옛 번호·범위 밖 고르기는 값을 바꾸지 않고 거절은 닫힘·목록 없는 칸을 누르면 닫히고 가짜 `input` 은 열지 않음·`search` 는 열고 `date`·readonly 는 열지 않음·상관없는 상자 스크롤은 두고 문서 스크롤은 닫음·이동하면 닫힘·옵션 300 은 256·긴 레이블은 512 바이트로 잘려 앞쪽만·같은 출처 iframe 은 아직 열지 않고 주 프레임 칸은 엶·렌더러가 죽으면 닫힘, W10a: 첨부 다운로드가 `download_begin`(제안 이름·MIME·크기)으로 오고 엉뚱한 브라우저의 결정은 버리며 판정자가 정한 경로로 끝까지 받아 내용이 같고 격리 표지가 붙음·제어 문자와 `/` 를 품은 이름이 다듬어져 옴·빈 경로 결정은 `canceled` 뒤 갱신도 파일도 없음·5000 바이트 data: 주소는 2048 바이트로 줄여 옴·느린 다운로드의 진행 갱신이 2 초에 12 번을 넘지 않고(Chromium 도 모아 보낸다 — sidecar 의 250 ms 간격은 이 판정으로 갈리지 않는다) 엉뚱한 브라우저의 취소는 버림·받는 중 취소하면 `canceled` 와 덜 받은 파일 삭제·받는 중 브라우저를 닫으면 `browser_closed`(Chromium 이 서버 연결을 끊고 받던 파일을 지운다)·숨기고 about:blank 로 보낸 브라우저는 결정 뒤·결정 전 모두 끝까지 받고 새 문서 표지가 옴(W10c)·받는 중 스스로 닫는 페이지는 닫히지 않고 `page_close_kept` 가 오며 숨겨 끝까지 받은 뒤 maru 의 닫기는 그대로 닫힘·받는 도중 host 를 SIGKILL 하고 같은 프로필로 다시 띄우면 Chromium 이 받던 ` (1)` 형제를 스스로 지움(W10d)·사용자 동작 없는 둘째 자동 다운로드는 「여러 파일 받기」 권한을 묻고 허용하면 받음·새 문서 표지(`page_started`)는 불러올 때와 다른 문서로 갈 때만 오고 pushState·다운로드가 된 이동에는 없음·maru 처럼 미리 만든 파일이 있으면 Chromium 은 ` (1)` 을 붙인 형제에 받고(미리 만든 파일은 0 바이트 — W10d 정정) 취소 뒤 미리 만든 파일이 남고 완료 내용이 같음·결정을 2 초 늦게 보내도 받기를 잇고 취소 뒤에도 미리 만든 파일이 남음·결정을 10 초 미뤄도(W10b 매번 묻기) 64 MiB 를 끝까지 받고 그동안 받아 둔 것이 프로필의 `download-staging` 에 있고 `~/Downloads` 에 연 임시 파일이 없음·host 가 프로필을 잡은 뒤 지난번이 받아 둔 것을 비우고 잠금에 막힌 두 번째 host 는 남김·업로드 파일 선택 창의 처음 경로가 그 숨은 폴더가 아님(환경 `MARU_JUDGE_XVOL_DIR` 를 주면 다른 볼륨의 받을 자리도 잰다 — 판정 수에 들지 않는다), 끝에 이 빌드의 크래시 보고 0 — 단독 모드는 판정 전에 host 를 한 번 띄워 빈 페이지를 불러 보고(프로필 `<뿌리>/w`, 판정이 아니다 — `warm-up:` 줄에 걸린 시간, 새로 빌드한 x86_64 설치물의 첫 실행은 Rosetta 번역으로 수십 초), 팝업만은 `--popup`, 툴팁만은 `--tooltip`, 우클릭 메뉴만은 `--contextmenu`, 끌어 놓기만은 `--drag`, 새 탭만은 `--newtab`, 팝업 이어 받기만은 `--popupadopt`, 동영상·오디오 메뉴만은 `--media`, 물어보고 닫기만은 `--closeask`, 제안 목록만은 `--datalist`, 다운로드만은 `--download`, 입력만은 `zig-out/web-sidecar/maru-web-judge --input zig-out/web-sidecar <빈 0700 디렉터리>`, 대화상자만은 `--dialogs`, 권한만은 `--permissions`). CEF 를 모르는 부분의 시험은 `zig build test-web-sidecar`(순수 시험 95 개 + manifest 생성기 1 개)이고, 순수 시험은 macOS 의 기본 `test` 와 macOS CI 의 `test-macos-only` 에, manifest 시험은 모든 대상의 기본 `test` 에 걸려 있다(W7a1 — 그 전에는 순수 시험이 CI 어디에서도 안 돌았다). 앱이 sidecar 를 쓰는 것(W3b)은 `mise run web-osr-smoke`(로컬 — sidecar·앱을 빌드하고 `tools/test-macos-web-osr-smoke.sh` 로 자식 sidecar·시험 페이지 요청·죽인 뒤 재시작과 같은 주소 재개·재시작 예산·프로필 0700·종료 뒤 고아 0, W3c 는 스크린샷으로 본문을 빈틈없이 채우는지·애니메이션 페이지를 페이지의 rAF 를 따라 다시 그리는지(페이지가 돌기 시작한 뒤의 1 초 구간마다 페이지와 앱이 함께 진행하고 창 전체에서 앱이 그린 수가 페이지 rAF 수에 견줘 모자라지 않은가 — 대본의 `mark`·`frames` 표본과 페이지의 rAF 알림으로 잰다, 앱·sidecar 준비 시간은 세지 않는다)·정적 페이지에서는 다시 그리지 않는지를, W4b 는 앱이 대본(`MARU_WEB_OSR_TEST_INPUT` — 스모크 전용)을 읽어 Swift 와 같은 ABI 로 넣은 포인터 입력이 페이지에 닿는지(클릭 좌표 상대·절대, 더블·우·가운데 클릭, 본문 밖까지 이어지는 끌기 선택, 끄는 중 오른쪽을 눌러도 왼쪽 뗌 유지, hover·leave, 키보드로 연 오버레이에 leave, 휠 줄 → 픽셀, 팔레트가 열리면 막힘·Esc 로 닫으면 다시 닿음, 뒤로 버튼), W4c 는 키보드(평문 keydown 뒤 글자·Enter·Backspace·한글 조합과 확정·keydown 순서 전체·⌃E·⌘A·⌘Z·⌘R·조합 중 오버레이의 조합 확정과 초점 이동·한글 Space/Enter 가 확정 뒤 동작·확정만 하는 Enter·마지막 자모 Backspace 와 Esc 의 조합 취소·후보창에서 고른 글이 조합을 대신함 — `unmarkText` 뒤 두 번 들어가지 않음)를 페이지가 보낸 `/ev` 요청으로 본다. W6a② 는 `<select>` 목록이 select 아래에 그려지고 Esc 뒤 사라지는지(스크린샷)와 열린 목록에서 글자로 항목을 고르는지(입력기 없이 — `osr_key` phase 3)를, W6l② 는 그림만 있는 끌기(PNG·TIFF)가 보통의 업로드 칸(끌기에 Files 가 있을 때만 받음)에 `image.png` 파일로 가고 글이 함께면 붙지 않는지(대본 `drag … png`·`… pngtext`·`… tiff`)를, W6l① 은 링크를 주소 띠·웹 pane 의 빈 탭 막대·웹 탭 머리에 놓으면 그 탭·새 웹 탭이 그 주소를 부르고 `javascript:` 는 거절되는지(대본 `droplink` — Zig 의 hit-test 로 찾은 자리)를, W6n 은 안내 토스트가 떠 있는 동안에도 hover 가 페이지로 가 툴팁이 달리고 토스트는 남는지(설정 엔진을 바꿔 다시 불러 토스트를 띄움)를, W6m② 는 제안 목록(datalist)을 칸 바로 아래·왼쪽을 맞춘 macOS 네이티브 창으로 띄우는지(스크린샷의 칸과 창 자리·창 내용 스냅숏의 강조 행·잘린 행 없음) 처음엔 강조 없이 ↓↑ 로 옮긴 강조를 Enter 가 고르면 페이지에 들어가는지·행 위 움직임 강조와 행 누르기(창 밖에서 떼면 고르지 않음)·Esc 는 목록만 닫고 닫힌 칸의 ↓ 는 페이지가 받아 다시 여는지·열린 목록의 키는 페이지에 가지 않는지·팔레트를 열면 거두고 닫아도 다시 뜨지 않는지·사용자 입력 없이 페이지가 연 목록(`execCommand`)은 뜨지 않는지·뜬 직후 0.5 초의 누르기는 고르지 않는지(대본 `datalist`·`dlmouse`·`dlsnap`)를, W6m③ 은 열린 shadow DOM 안 칸과 다른 출처 iframe 안 칸의 목록 창이 그 칸 바로 아래에 뜨는지(스크린샷의 빨강·파랑 칸과 창 자리)·iframe 칸에 글자를 치면 그 자리에서 다시 거르는지를, W10a 는 누른 링크의 다운로드(`download` 속성·첨부)가 `~/Downloads` 에 받아지고 같은 이름이면 「(1)」이 붙어 목록에도 그 이름으로 보이며 끝난 파일마다 격리 표지·임시 파일 없음·목록 창이 뜨는지·받는 중 취소하면 파일이 없는지·실행될 수 있는 파일도 누른 것은 보류하지 않고 받는지·페이지가 스스로 받으려는 실행될 수 있는 파일은 보류되어(목록 창은 뜬다) 받기 전에는 파일이 없고 받기를 누르면 격리 표지와 함께 받아지는지(대본 `downloads`·`dlact`)를, W10b 는 `browser.download-ask = true` 에서 누른 다운로드가 저장 창(대본 `dlanswer` 가 답한다)이 고른 폴더·이름에 받아지고 있던 이름은 덮어쓰며 `~/Downloads` 에는 아무것도 없는지·저장 창을 취소하면 받지 않는지·사용자 동작 없는 보통 파일도 보류되고 목록의 받기가 목록 창에 저장 창을 띄워 고른 곳에 받는지·고른 파일에 격리 표지·진짜 저장 창을 종료·창 닫힘과 같은 끝 코드(`.abort`, 대본 `dlpanels`)로 치우면 보류로 돌아오는지를, W10c 는 받는 중 ⌘W 로 닫은 탭의 다운로드가 끝까지 받아지고(격리 표지) 다 받으면 숨긴 브라우저가 닫히는지(앱 보고 `download-park`)·`target=_blank` 팝업(느린 3 MB — 닫힌 뒤 숨겨 끝까지 받는지)과 가운데 클릭으로 연 새 탭이 첨부만 받으면 닫히고 파일은 받아지는지·`browser.download-ask = true` 면 그 새 탭에서 저장 창이 곧바로 뜨는지(`via=tab`)를, W10d 는 팝업이 받다가 스스로 닫거나 연 페이지가 주차된 팝업을 닫아도 3 MB 를 끝까지 받는지·받는 중 SIGKILL 한 앱과 sidecar 가 남긴 `.maru-part`(maru 의 기록)와 Chromium 의 ` (1)` 형제(Chromium)가 다음 실행 뒤 없는지를, W10e 는 받는 중인 웹 탭을 닫고 마지막 셸이 끝나면 창은 숨고 앱이 끝까지 받은 뒤 스스로 끝나는지(시험 셸은 이 스모크의 session host 자식만 끝낸다 — 종료 코드 0 이어야 한다)를, 끝난 셸의 정리는 웹 탭을 닫고 마지막 셸을 끝내면 앱이 스스로 0 으로 끝나는지와 웹 패널 없이 셸이 이미 끝난 창이 시험 시간 끝의 종료에서 0 으로 끝나는지(둘 다 session host `fatal integrity` 가 없어야 한다)를, 종료 및 세션 끝내기는 종료 확인의 「종료 및 세션 끝내기」(키 D)를 셸이 시작 직후 끝나 남은 창에서 한 번, 셸 셋에서 세 번 골라 시험 시간보다 일찍 0 으로 끝나고 integrity 실패가 없으며 이 스모크의 session host 아래 시험 셸이 실행 전보다 늘지 않는지(「종료」는 셸을 남긴다), 그리고 그 길을 정말 탔는지(고르기 전 7~9 초에 셸 셋은 새 셸 3 이상, 끝난 셸 창은 새 셸 0 이고 summary `exit_events` ≥ 1)를, W6k 는 페이지 alert 가 떠 있는 채(하나·끝없이) 시험 시간이 끝나도 앱이 종료 코드 0 으로 끝나는지(대화상자를 취소로 치움 — 끝나지 않으면 감시가 끄고 실패)를, W6j 는 탭 닫기의 떠나기 확인(대본 `key` ⌘W·Enter·`sheet-answer` — maru 확인 뒤 페이지 질문, 머무르기면 탭이 계속 돌고 다시 닫아 떠나기면 닫힘·처리기 없는 페이지는 묻지 않고 닫힘·둘째 창의 유일한 웹 탭을 닫으면 그 창이 닫힘·처리기가 멈춘 페이지는 2 초 뒤 닫힘)를, W6i 는 창 둘 중 하나를 닫으면 그 창의 Chromium 페이지도 멈추는지(대본 `closewindow` — 영속 세션을 끈 설정, 둘째 창을 닫은 뒤 첫 창의 페이지만 요청을 이어 감)를, W6h② 는 오디오 우클릭 메뉴(대본 `menupick 연속 재생` — 문구·체크 표시 `✓`·꺼짐과 같은 주소 오디오 둘 중 우클릭한 것만 켜지고 다음 메뉴에 체크)를, W6h① 은 우클릭 메뉴 빈칸(대본 `menupick` — 「새 창에서 링크 열기」가 둘째 maru 창을 만들고 그 웹 탭이 링크를 부르는지·「새 탭에서 이미지 열기」가 뒤 탭으로 그 이미지를 부르는지·설정 `browser.search-url` 을 시험 서버로 둔 「…에서 '…' 검색」이 앞 탭으로 `/search?q=` 를 부르는지)를, W6g 는 창이 뒤에 있을 때의 첫 누름(대본 `firstmouse` — Chromium 본문은 `acceptsFirstMouse` 1, 창 맨 위는 0, 대상이 다른 창이어도 그 창의 본문이면 1 이고 누름이 그 창 페이지로 — `firstmouse … last`·`lastview`, 알림 토스트가 떠 있으면 0·닫으면 1)을, W6f② 는 원래 페이지와 이어진 팝업(누르면 `window.open` 이 maru 가 맡긴 번호의 팝업 브라우저로 원래 탭 오른쪽에 붙고 — `osr-test newtab … adopted=true` — 팝업의 `postMessage` 가 원래 페이지에, 원래 페이지의 `close()` 에 그 탭이 닫히고 원래 탭이 다시 활성 — 오른쪽에 가운데 클릭 뒤 탭을 먼저 둔다, 닫지 않는 판의 스크린샷에 팝업 페이지)를, W6e 는 페이지가 연 새 탭(가운데 클릭 두 번은 지금 탭 오른쪽에 차례대로 뒤 탭, 그다음 `target=_blank` 클릭은 그 뒤에 앞 탭 — 판정 모드에서 앱이 적는 `osr-test newtab` 자리와 새 탭이 부른 주소)을, W6d③ 은 이미지를 끌어내 파일로(끌기를 끝낸 뒤 대본 `dragout promise <폴더>` — 대리자가 sidecar 에 내용을 청해 그 폴더에 안전한 이름으로 쓰고 두 번째는 덮어쓰지 않으며 서버 바이트 그대로·quarantine 표지)를, W6d② 는 페이지에서 끌어내기(판정 모드 `MARU_WEB_OSR_TEST_DRAG_OUT` — 세션 대신 끌기 pasteboard·그림을 보고, 대본 `dragout move|drop|cancel` 로 maru 안 이동 칸에 놓기·사용자 정의 형식·dragend·mouseup 없음·취소)를, W6d① 은 Chromium 탭 본문에 끌어 놓기(대본 `drag` — 가짜 끌기 정보로 view 의 끌기 메서드를 불러 받는 칸의 동작·끄는 동안 파일 0·놓은 파일 이름·크기·내용, 글 칸, 이동·거절 칸, 팔레트가 열리면 터미널 드롭 경로가 거절, 주소 형식 `file://` 은 파일이 아님, 나가면 leave)를, W6c② 는 우클릭 메뉴의 항목(빈 곳·링크·입력 칸·선택 글 — 한국어 Chrome 문구)과 고른 것의 실행(새로고침·모두 선택), 누른 채 뜬 메뉴 뒤 hover·대신 보낸 떼기, 창이 둘일 때의 메뉴, 이동하면 닫힘을(판정 모드 `MARU_WEB_OSR_TEST_CONTEXT_MENU` — 메뉴를 띄우지 않고 대본 `ctxmenu`·`menupick`·`menuclose`; 다른 단계와 시험기는 `cancel` 로 곧바로 취소), W6b 는 title 위에 올리면 maru 가 view 에 macOS 툴팁을 여러 줄 글로 달고 빈 곳·팔레트에서 떼고, 누르면 떼었다 다음 움직임에 다시 다는지, 영역이 포인터가 있는 본문인지·멈춘 채 분할하면 작아진 본문으로 옮기는지(대본 `tooltip` — 셸에서 띄운 앱은 맨 앞이 아니라 macOS 가 실제로 띄우지는 않는다)를 본다. W4d① 은 설정 `browser.engine` 으로 가짜 prefix 의 brew 모양 keg(`Cellar/maru-chromium/<버전>/libexec` 실제 파일과 `opt` 링크)를 켜고 빈 prefix 는 WebKit 으로, W7a2 는 sidecar 가 임시 홈의 실행 사본(`~/Library/Caches/maru/web-osr-run/run-*`)에서 도는지·크래시 뒤와 앱 종료 뒤 사본이 남지 않는지·keg 안에 그룹이 쓸 수 있는 파일이 있으면 띄우지 않고 이유(`writable_by_others`)를 남기는지·캐시 뿌리가 0755 면 brew 설치를 띄우지 않는지·사본을 만든 뒤 프로필을 못 만들면 사본을 지우는지·같은 앱을 ad-hoc 으로 `--options runtime` 서명하면 `MARU_WEB_OSR_DIR`·`HOMEBREW_PREFIX` 를 무시하는지를 본다(실제 `maru-chromium` 이 설치된 기계에서는 `HOMEBREW_PREFIX` 쪽을 건너뛰고 그렇다고 출력한다. 이 단계의 앱은 `HOME` 대신 계정 홈을 써서 엔진을 정할 때 **실제** `~/Library/Caches/maru/web-osr-run` 의 잠기지 않은 옛 사본을 청소한다 — 스모크는 전후 목록이 같아야 통과하므로 옛 사본이 남아 있거나 스모크 도중 실제 maru 로 Chromium 탭을 열고 닫으면 실패한다). 애니메이션 빈도 판정은 화면이 잠겨 있으면 떨어지고, 키보드 판정은 입력 소스가 영문(ABC)이어야 맞는다). W4d② 앱 안 시험기는 `mise run web-osr-tester`(`tools/test-macos-web-osr-tester.sh` — Chromium 탭 입력을 Swift 한 겹부터 넣는다: 앱 자기 프로세스에만 보낸 진짜 키 이벤트, view 마우스 메서드, 커서·후보창 자리·오버레이·새 창. 앱을 앞으로 올리지 않고 입력 소스·클립보드·포인터를 건드리지 않는다. W5a 는 JS 대화상자·떠나기 확인·파일 선택이 maru 창에 붙는 sheet 로 뜨는지·출처 제목·한글 답·입력 보호·폴더 확인·실제 열기 창의 형식 제한·억제·초점 없는 pane 은 기다림·sidecar 가 죽으면 sheet 닫힘을, W5b 는 권한 요청 sheet(출처·목록·기억 안내·허용·차단·닫기)·다시 청하면 sheet 없이 기억한 답·macOS 가 막으면 설정 안내·안내 뒤에 온 요청은 기다림·묻는 동안 페이지가 떠나면 닫힘을, W5b2 는 위치(macOS 가 막으면 안내·허용하면 좌표·같은 페이지는 같은 좌표·새 문서에서 다시 청하면 sheet 없이 새 좌표 — CoreLocation 은 `macos-location` 으로 대신 답한다)를, W5c 는 웹 알림이 maru 알림(「출처 · 제목」·본문)으로 뜨는지·maru 알림을 누르면 페이지 `onclick`·`notifications.web = false` 면 뜨지 않음을 본다)와 `mise run web-osr-tester-live`(자리 비움 모드 — maru 를 앞으로 올리고 진짜 한글 입력기·포인터·클립보드로 친다, 끝나면 되돌린다. **자리를 비웠을 때만**). 앱에서 켜려면 설정 `browser.engine = chromium`(설치된 `maru-chromium` 이 필요 — W7) 또는 개발용 `MARU_WEB_OSR_DIR=$PWD/zig-out/web-sidecar`(환경변수가 먼저, 앱을 다시 시작해야 적용)
- [macOS 브라우저 미디어 시험과 개발용 CEF 빌드](browser-media.md)는 WebM, MP4, 분할 MP4, HLS, AAC를 실제 앱에서 확인한다. 기본 빌드와 CI는 이 선택 시험을 실행하지 않는다.
- macOS Mermaid native 성능 gate: `mise run macos-mermaid-perf` (`ReleaseSafe`; Debug 빌드 오버헤드가 helper의 제품 cold 5초/warm 2초 end-to-end deadline과 native tick 예산을 왜곡하지 않게 한다. `tests/artifacts/perf/live-preview-macos.json`; 제품과 같은 `MermaidProductTickAdapter`·`MermaidAcceptedResultDrainer` 1,000 tick, exact 512 KiB accepted SVG copy/decode≤20ms, helper queue/restart/latch, completion drain≤8, tick의 process/pipe/blocking wait 0을 검증한다)
- macOS Swift app host app shell 빌드: `mise run macos-app-build` (`zig-out/bin/maru-macos-app`를 만든다. 이 executable은 Zig ABI static library를 링크하고, Swift placeholder window 뒤에서 Zig app session ABI를 호출할 수 있어야 한다)
- 네이티브 편집기 IME 범위·재변환·멀티커서 제품 콜백: `mise run macos-editor-ime-smoke`. `NSTextInputClient`를 실제 앱에서 호출하고 별도 fixture 파일을 저장해 결과를 비교한다. 실제 한국어 입력 소스의 이벤트 검증은 `mise run macos-editor-ime-live-smoke`다. 후자는 창을 활성화하고 입력 소스를 일시 변경하며 매 입력 전 포커스를 확인하고 끝에 원래 소스로 복원한다. 각 HID 키 뒤 실제 문자열·UTF-16 caret·marked 범위의 정합성을 검사하고, 해당 키의 콜백 종류·교체 범위를 summary에 남긴다. `hasMarkedText`가 항상 참이라고 가정하지 않으며 직접 범위 교체로 조합하는 입력기도 같은 결과를 요구한다. 둘 다 opt-in이며 `/tmp/maru-editor-ime.*`에 판정과 진단을 남긴다. 설정·세션·캐시와 편집기 백업(`MARU_EDITOR_BACKUP_ROOT`, 절대 경로만 허용)을 fixture 아래로 격리한다.
- 줄바꿈된 편집기 한자 후보창: `mise run macos-editor-ime-wrapped-candidate-smoke`. 640×700 테스트 창과 `input.option-as-meta=false`·`input.ime-enter=commit-only` 설정으로 실제 한국어 HID를 보내 시각 행 아래의 5곳에서 조합하고 Option+Return으로 후보창을 열어 단일 창 PNG·SHA-256·한자 OCR과 caret 인접 위치를 확인한다. Enter 확정·저장·입력 소스 복원까지 검사하며 `editor-wrapped-candidates.json`과 캡처를 fixture에 남긴다. 잠금 해제와 현재 앱 서명에 연결된 손쉬운 사용·화면 기록 권한이 필요하다.
- macOS Swift app host app shell 실행: `mise run macos-app` (지속 실행되는 `NSApplication` window를 띄우고 Zig 쪽 interactive shell surface와 `FrameLoop`를 설정형 timer로 tick한다. 기본은 `render.frame-rate = 60`이며 Cmd+, 설정 화면에서 30~120Hz로 바꿀 수 있다. view의 `keyDown`, window resize, window close는 app session ABI로 내려간다. CoreText로 shape/raster한 glyph를 Metal로 그리며, HiDPI(Retina)와 번들된 JetBrains Mono를 쓴다. summary에 `terminal_surface=true`와 frame/output/input/resize/close 통계, `diag_*`(화면/창 scale, cell 픽셀 크기)를 남긴다)
- **렌더링·입력 디버그**: `MARU_DEBUG=1 mise run macos-app`로 켠다. ad-hoc getenv/fprintf가 아니라 진단을 데이터가 있는 곳에 둔다. (1) glyph rasterize 경로(`coretext_raster.zig`)에서 `std.log.scoped(.font_metrics)`로 `cell=…x… slot=…x…`(cache_key cell 메트릭 vs atlas slot 크기)와 codepoint/scale_milli/ink/status를 stderr로 찍는다 — cell과 slot이 어긋나면(slot ≠ cell × span) 글자 간격 버그라, 이 비교로 "m i s e" 류를 바로 잡는다. (2) 창 제목줄에 live `scr/win/cell/draw`(화면·창 backing scale, cell 픽셀, drawable 폭)를 띄운다. (3) summary 파일에 `diag_*`(화면/창 scale, cell, drawable) 필드를 덧붙인다. (4) 입력 경로 트레이싱: `SurfaceRuntime.debug_input`이 켜져 PTY로 나가는 입력 바이트를 escape해 `core->pty NB: …`로 찍는다 — 키 인코딩(`Cmd+←`→`\x01`, 기능키 `\e[5~` 등)·붙여넣기·zsh SIGWINCH redraw 시퀀스가 실제로 무엇을 보내는지 PTY 캡처 없이 본다. env 미설정 시 일반 실행/summary 계약에는 영향이 없다(로깅도 제목도 diag 필드도 안 나온다)
- **편집기 pane 렌더 관측**: `MARU_DEBUG=1`이면 `app_session.zig`의 편집기 렌더 블록이 `std.log.scoped(.editor)`로 프레임마다 `pane rect=(x,y wxh) lines=… ops=… visual_rows=… grid=colsxrows cells=…` 한 줄을 찍는다(lowering 실패면 `pane lowering failed: …`). "본문이 비었다"의 원인을 ⑴ 사각이 0이라 op이 안 나옴 ⑵ op은 나왔는데 셀이 0 ⑶ 셀까지 갔는데 합성이 덮음으로 가른다 — 셋은 고치는 자리가 다르다(단일 출처 [native-editor-visual-mapping.md §4.1b](native-editor-visual-mapping.md)). 예: `MARU_DEBUG=1 MARU_NATIVE_EDITOR=<절대 파일 경로> MARU_SCREENSHOT=/tmp/ed.ppm MARU_SCREENSHOT_DELAY_MS=2000 ./zig-out/Maru.app/Contents/MacOS/maru-macos-app 2> /tmp/ed.log` → `grep '(editor)' /tmp/ed.log`와 캡처를 함께 본다.
- **텍스트 파일을 CM6로 되돌려 열기**: 탐색기에서 클릭한 텍스트 파일(`.text` kind)은 **기본이 네이티브 편집기**다(2026-08-19). 네이티브는 아직 읽기 전용이라 **그 파일을 고칠 수 없으므로**, 편집해야 하면 `MARU_NATIVE_TEXT=0 mise run macos-app`으로 CM6를 부른다(단일 출처 [plans/native-editor.md](plans/native-editor.md) N1). UTF-8이 아니거나 상한을 넘어 네이티브가 못 읽는 파일은 기본 상태에서도 조용히 CM6로 열린다. 시작할 때 한 파일만 여는 `MARU_NATIVE_EDITOR`는 이제 필요 없다 — 아무 파일이나 클릭해서 연다.
- **sync(2026) 게이트 관측**: `MARU_DEBUG=1`이면 `app_session.zig`의 `logSyncGateDiag`가 `std.log.scoped(.sync)`로 tick별 sync hold/투영 결정을 한 줄씩 stderr에 찍는다(`active`·`hold/timeout`·`gproj`·`cproj`·`esuadv`/`scr`=투영 unblock 실제 이유·`bsu/esu`=리더 처리 BSU/ESU 누적·`voff` 등). 폴링 렌더 루프가 라이브 프레임을 언제 붙잡고 언제 flush하는지, `maru ssh` 원격 sync 어긋남이 어디서 나는지 본다(단일 출처 [io-render-present.md §11.6](io-render-present.md)). 캡처한 로그는 `python3 tools/sync/analyze_sync_log.py <log>`로 half-frame(active 중 grid 투영) 원인(esu_edge/timeout/scroll/force)을 자동 분해한다. **로그 자리 주의**: 앱은 stderr 가 `/dev/null` 일 때(Dock·Finder 실행)만 **자기 stderr 를 `$XDG_CACHE_HOME`(없으면 `$HOME/.cache`)`/maru/app.log` 로 스스로 돌린다**(`app_host_abi.zig` 의 리디렉션 + 4MB 캡). 셸에서 `2> log` 로 받으면 **그 파일**에 쌓인다(2026-10-02 전에는 「tty 가 아니면」 돌려서 빈 파일이 남았다). Dock·Finder 로 띄운 앱의 로그는 그 캐시 파일에서 읽는다. 예: `MARU_DEBUG=1 ./zig-out/Maru.app/Contents/MacOS/maru-macos-app 2> /tmp/sync.log &` → `python3 tools/sync/analyze_sync_log.py /tmp/sync.log`.
- **프레임 타이밍 관측(스피너 지연 진단)**: `MARU_DEBUG=1`이면 `app_session.zig`의 `logFrameTime`이 `std.log.scoped(.frametime)`로 tick의 wall-clock을 단계별(`pre`·`titles`=syncAutoTitles 전체 코어 lock·`drain`=리더 PTY pump·`mid`·`project`=활성 surface CoreText build+투영)로 분해해 찍는다. 느린 tick(총>8ms)은 `SLOW total=…ms … project=…` 한 줄, 약 1초 창마다 `window=…s rate=…Hz … | titles=…% drain=…% project=…%` 요약. 스피너/blink cadence가 tick 카운트에 묶여 무거운 tick이 실효 tick rate를 떨어뜨리는(탭 전환 reshape=project vs SSH lock 경합=titles/drain) 지배 요인을 데이터로 가른다(단일 출처 [io-render-present.md §10.5](io-render-present.md)). 예: 탭 전환/원격 쉘 포커스를 반복하며 `MARU_DEBUG=1 ./zig-out/Maru.app/Contents/MacOS/maru-macos-app 2> /tmp/maru-ft.log` → `grep '(frametime)' /tmp/maru-ft.log`로 `SLOW`의 지배 단계와 창 요약의 rate 하락을 본다.
- **에이전트 상태(사이드바 카드) 검증**: `MARU_DEBUG=1 mise run macos-app`에서 실제 claude/codex를 실행하고 prompt→작업→권한 질문→ESC 중단→새 작업 순서를 반복한다. stderr의 `agent previous=… state=… rule=…` 로그와 카드가 함께 `idle→running→blocked/idle`로 바뀌는지, 화면 증거를 지우면 700ms 뒤 `unknown`이 되는지 확인한다. provider 훅·트랜스크립트는 사용하지 않으므로 부모 세션 환경을 별도로 해제할 필요가 없다(단일 출처 [agent-session.md "검증"](agent-session.md)).
- **제품 renderer 스크린샷**: `MARU_SCREENSHOT=/tmp/maru.ppm mise run macos-app`로 켠다. 제품 Metal renderer가 내용이 있는 첫 frame을 화면(CAMetalLayer drawable)이 아니라 같은 크기·픽셀포맷 오프스크린 텍스처에 그려 BGRA readback 후 PPM(P6)으로 그 경로에 쓰고 프로세스를 종료한다("한 frame 캡처 후 종료"). drawable은 `framebufferOnly=true`라 직접 못 읽으므로 오프스크린에 그린다. PPM은 smoke와 같은 `maru_ppm_writer.h`를 공유하며, `sips -s format png /tmp/maru.ppm --out /tmp/maru.png`로 변환해 본다. env 미설정 시 이 경로는 전혀 타지 않아 일반 실행/frame-loop present에 영향이 없다. 셀 readback gate가 없는 시각 확인용 하니스다(자동 시각 회귀 비교는 후속). **PTY 출력을 찍으려면 `MARU_SCREENSHOT_DELAY_MS=2500`을 함께 준다** — 첫 frame은 탭바/커서만으로 '내용'이 돼 셸 출력 도착 전에 캡처가 끝나므로, 이 지연이 캡처를 "내용 첫 frame 시점부터 N ms 지난 다음 frame"으로 늦춘다(예: `MARU_CONFIG=<테스트 config> MARU_SCREENSHOT=/tmp/x.ppm MARU_SCREENSHOT_DELAY_MS=2500 mise run macos-app` + config `shell.command`로 색 테스트 스크립트 실행 — 라이트 테마 가독성 검증에 쓴 패턴).
- **Retina(2x)로 찍기**: `MARU_SCREENSHOT_RENDER_SCALE_MILLI=2000`(값은 `1000`·`2000` 만, 그 밖이면 물리 배율)을 함께 주면 화면이 1x 여도 drawable·resize·포인터 투영을 2x 로 잡아 PPM 이 두 배 크기로 나온다. 2x 에서만 드러나는 기하 결함을 화면으로 볼 때 쓴다(자세한 것은 [status-bar.md](status-bar.md) 스크린샷 절).
- **스크린샷이 안 찍히면 멈추지 않고 끝난다**(2026-10-12): 마감 `MARU_SCREENSHOT_TIMEOUT_MS`(기본 60 초 + `MARU_SCREENSHOT_DELAY_MS`, 0 이하면 끔)까지 PPM 이 안 쓰이면 앱이 `MARU_SCREENSHOT: …ms 안에 캡처하지 못했다 — <단계> [<콘솔 상태>] → <경로>` 를 stderr 에 남기고 **75**(EX_TEMPFAIL)로 끝난다. 단계는 「AppKit 이 `applicationDidFinishLaunching` 을 부르지 않았다」(앱 초기화 전) 또는 「앱은 떴지만 내용 있는 첫 frame 이 안 왔다」다. **앞의 것 + `cgsession=none` 이면 콘솔이 잠긴 것**이다 — 화면이 잠겼거나 로그아웃·사용자 전환으로 이 GUI 세션이 화면에 없으면 AppKit 이 앱 실행을 끝내지 못한다(`ioreg -n Root -d1 | grep IOConsoleLocked` 가 `Yes`). 앱 결함이 아니므로 화면 잠금을 풀고 다시 찍는다. 예전에는 이 상태에서 아무 출력 없이 영영 기다렸다(실측 10 분 넘게 두 번).
- **원격 파일 트리 실측 캡처(RF3a·RF4)**: `MARU_OPEN_EXPLORER=1`이 도크를 탐색기 뷰로 **유지**하고(첫 frame 한 번이 아니라 매 tick 재단언 — 원격 SCM follow가 나중 tick에 뷰를 덮는다), `MARU_OPEN_EXPLORER_FILE=<원격 절대경로>`가 그 파일 행을 **클릭과 같은 길**(`activateFileTreeRow`)로 한 번 연다. 원격 pane을 만드는 결정론적 방법은 `MARU_CONFIG`의 `shell.command`를 «OSC 5379+OSC 7을 찍고 `sleep`하는 스크립트»로 두고 `MARU_FORCE_SPLIT=1`로 그 셸의 새 pane을 띄우는 것이다 — 프롬프트가 있는 셸은 매 프롬프트마다 자기 OSC 7로 로컬 cwd를 되보고해 `MARU_FORCE_REMOTE_SCM`과 경합한다(실측). 캡처 하니스는 마지막 셸 pane을 활성으로 돌려놓는다(복원된 workspace의 활성이 편집기면 follow 게이트가 안 선다). 예: `MARU_CONFIG=/tmp/rf-config MARU_SCREENSHOT=/tmp/rf.ppm MARU_SCREENSHOT_DELAY_MS=20000 MARU_FORCE_SPLIT=1 MARU_OPEN_EXPLORER=1 MARU_OPEN_EXPLORER_FILE=/home/u/proj/build.zig ./zig-out/Maru.app/Contents/MacOS/maru-macos-app`. 전부 env 미설정 시 무동작하는 디버그 훅이다([계획 §10.7](plans/remote-file-tree.md)).
- **원격 트리 변경 실측 캡처(RF6b·RF6c)**: `MARU_OPEN_EXPLORER_RENAME=<원격 절대경로>|<새 이름>`이 그 행을 골라 **제품 문**(`enqueueFileTreeEdit` — 원격 갈림이 사는 자리)으로 이름을 바꾸고, `MARU_OPEN_EXPLORER_DELETE=<원격 절대경로>`가 삭제를 **요청**한다(확인 모달까지 — 확인을 누르는 것은 사람의 몫이라 픽스처가 대신하지 않는다). 원격 pane을 만드는 방법은 위 항목과 같다. ⚠️ 헬퍼 **판을 올린 직후 첫 캡처는 「못 읽는다」로 뜬다** — 설치가 그 tick을 가져가므로 두 번 돌리거나 지연을 더 준다([계획 §10.12](plans/remote-file-tree.md)).
- **파일 도크 FP3 시각 픽스처**: `MARU_FILE_PANEL=<절대 파일 경로> MARU_SCREENSHOT=/tmp/file-panel.ppm mise run macos-app`로 right 도크 placeholder+탭/경로 밴드를 연다. `MARU_FILE_PANEL_DOCK=bottom`을 함께 주면 bottom 배치를 검증한다. 두 env는 미설정 시 무동작하는 디버그 훅이다.
- **세팅 화면 자동 열기(시각 확인)**: `MARU_OPEN_SETTINGS=1 mise run macos-app`(또는 `MARU_OPEN_SETTINGS=1 MARU_SCREENSHOT=/tmp/s.ppm ...`)로 켠다. 첫 frame에서 세팅 화면(⌘,)을 자동으로 연다 — 스크린샷 하니스가 입력 없이 모달 상태를 캡처하게 하는 디버그 훅(MARU_DEBUG와 같은 env-gate). `MARU_OPEN_SETTINGS_SECTION=N`을 함께 주면 0부터 시작하는 특정 섹션을 열고, `MARU_OPEN_SETTINGS_SEARCH=<쿼리>`를 함께 주면 검색 결과를 캡처한다. env 미설정이면 무동작(일반 실행은 ⌘,로 연다).
- **붙여넣기 자동 주입(시각 확인)**: `MARU_PASTE='echo hi\nrm -rf ~' MARU_SCREENSHOT=/tmp/p.ppm MARU_SCREENSHOT_DELAY_MS=1800 mise run macos-app`로 켠다. 첫 frame에서 그 텍스트를 붙여넣어(`pasteText`, `\n`은 실제 개행으로 해석) paste protection 확인 모달을 캡처한다(개행이 있으면 모달이 뜬다). MARU_OPEN_SETTINGS류 debug-gate로 env 미설정이면 무동작. 확인 모달이 첫 frame에 뜬 뒤 캡처하려면 `MARU_SCREENSHOT_DELAY_MS`로 살짝 늦춘다.
- **세션 trace 레코딩(replay용)**: `MARU_TRACE=/tmp/session.trace mise run macos-app`로 켠다. 세션의 base kind 이벤트(원시 PTY 출력·resize·process-exit·사용자 입력)를 `maru.trace.v1`로 그 파일에 **이벤트마다 증분 append**한다(`app/trace_recorder.zig`의 `TraceRecorder` — `SurfaceRuntime` 훅, host file writer에 write+flush). 굳힌 trace는 `observability.replay.replayTrace`로 GUI 없이 화면을 byte-for-byte 재생한다(회귀 fixture·오프라인 분석 — 단일 출처 [trace-replay.md](trace-replay.md)). opt-in(미설정이면 오버헤드 0), 8 MB 상한(초과 시 앞부분만 유효). **크래시가 나도 직전까지 디스크에 남아** 재생된다(clean 종료 불필요). 캡처한 trace를 **git fixture로 승격**하려면 먼저 `maru trace anonymize /tmp/s.trace out.trace`로 PII(홈 경로·IP·`user@host`·유저명, env HOME/USER 기준)를 일반화한다(구조 보존 → 여전히 재생 가능; 남은 `TOKEN=…` secret은 경고). ⚠️input 이벤트는 화면에 안 뜨는 타이핑(비밀번호 프롬프트 등)까지 담으니, 승격 전 반드시 사람 검토(익명화/가드는 bare 비밀을 못 잡는다). 예: `MARU_TRACE=/tmp/s.trace mise run macos-app` → `maru trace anonymize /tmp/s.trace tests/fixtures/traces/x.trace.txt` → `MARU_UPDATE_GOLDEN=1 zig build test-replay`로 golden 생성.
- **IME 콜백 트레이스**: `MARU_IME_DEBUG=1`(렌더링 디버그와 **독립된 게이트** — IME만 따로 켤 수 있다)이면 `MaruMetalTerminalView`가 입력기 콜백을 `[IME] …`로 stderr에 찍는다 — `keyDown`(`mods=[Cmd Ctrl Opt Shift]`·characters·keyCode), `doCommand:`(편집 selector), `insertText`/`setMarkedText`/`unmarkText`, 텍스트는 `U+XXXX` 코드포인트 + utf16 len으로 표기. 입력기가 실제로 보내는 콜백 순서·인자를 그대로 봐서 한글 조합·마지막 자모 삭제(insertText+deleteBackward 상쇄)·확정 후 커서 이동 같은 IME 동작을 실측으로 잡는다("추측 말고 캡처"). 물리 키가 어떻게 정규화되는지(keyDown 수정자/keyCode)도 이 게이트로 본다 — 이번 macOS 편집키 디버깅이 이 경로로 진행됐다.
- macOS Swift app host app shell smoke 실행: `mise run macos-app-smoke` (`MARU_MACOS_APP_SMOKE_MS=15000`으로 실제 AppKit/CAMetalLayer+WKWebView를 띄운다. 빌드 target은 원본 fixture를 `zig-out/`으로 복사하고 `MARU_FILE_PANEL_EDIT_SMOKE=1`을 명시한 뒤, FP4 Markdown 본문·로컬 SVG·renderer 격리뿐 아니라 새 파일의 기본 live mode, 초기 hydration과 경쟁한 dirty-sync의 완료형 recovery, FP11b `EditableProjection` running·decoration>0·일반 fragment iframe=0, 실제 AppKit 글자 입력→CM6 dirty→실제 `⌘S`의 Zig `WebKeyRoute.web_editor` 판정→pathless atomic write의 disk marker까지 확인한다. 저장 성공 뒤 isolated bridge로 test-only Mermaid hang을 제출하고 helper in-flight에서 실제 `WKWebView.reload()`을 호출해 provisional navigation의 exact Promise 취소와 pending reply 0도 검증한다. 이 마지막 reload는 editable recovery latch를 의도적으로 세우므로 이후 편집 성공을 주장하지 않는다. 이어 FP5 HTML fixture를 별도로 실행해 ephemeral store·브리지/스킴 핸들러 부재·부모 read scope·내부 SVG 성공·scope 밖 SVG 차단·top-level pin을 확인한다. Markdown 결과는 `zig-out/maru-macos-app/markdown.summary.txt`에 보존하고 마지막 HTML 결과는 `app.summary.txt`에 남긴다. 수동 `MARU_FILE_PANEL=<절대 .md|.html>`·`MARU_WEB_APP_ROOT=<web/dist>` 재현은 파일을 읽기만 하며, **복사한 테스트 Markdown을 실제로 수정·저장하려는 경우에만** `MARU_FILE_PANEL_EDIT_SMOKE=1`을 함께 준다.)
- CR6c 실제 AppKit 세션 복구 스모크: `mise run macos-session-host-recovery-smoke` (unique current daemon/manifest와 marker를 출력하는 `/bin/cat` runtime을 만든 뒤 실제 Swift 앱의 일반 launch discovery가 `Recovered Sessions` row를 그리게 한다. read-only published rect로 만든 실제 `NSEvent` click 전/후의 CAMetalLayer frame을 `zig-out/maru-macos-app/session-host-cr6c-home/captures/`에 남기고, row one-shot 소멸·remote Term/marker publication·실제 Quit confirm 뒤 runtime 생존과 controller/observer 0·bounded child cleanup을 검증한다. IME·OS clipboard·장시간 soak 완료를 뜻하지 않는다.)
- R1 실제 AppKit durable tombstone 다회 재실행 스모크: `mise run macos-session-host-r1-tombstone-smoke` (격리된 실제 Application Support의 ended manifest를 제품 앱이 복원하고 background checkpoint로 원자 교체한 뒤 실제 AppKit Quit/final-checkpoint 상태 기계로 스스로 종료한다. 그 생성본을 다시 입력으로 두 번째 실행·정상 Quit까지 반복하며 실행별 제품 summary의 ended state·입출력 0·final frame, exact handle/state, exit 0, `.bak`/temp 0과 두 생성본 byte equality를 검증한다. timeout trap의 `SIGKILL`은 실패 정리일 뿐 성공 관측이 아니다. ad-hoc 서명 제품 경계이며 provisioned Developer ID artifact 증거는 아니다.)
- signed durable tombstone leaf 계약: `zig build test-session-host-release-adapter-tombstone-evidence` (Debug·ReleaseFast에서 canonical leaf strict parser/writer와 mounted-candidate runner source boundary를 검증한다. 두 normal Quit/final checkpoint, 동일 ended handle/checkpoint bytes, recovery probe·attach·spawn 및 terminal 입출력 0, candidate/signing digest, exclusive `0600` publication이 범위다. 실제 Developer ID 제품 실행은 tag-only `session host tombstone product` job이 소유하며 이 로컬 gate만으로 provisioned 실행을 주장하지 않는다.)
- signed durable tombstone protected verdict: `zig build test-session-host-release-adapter-tombstone-workflow-record test-session-host-release-tombstone-workflow-verifier check-session-host-release-workflow` (Debug·ReleaseFast에서 tombstone 전용 completed job/deployment 선택, held leaf/bundle no-follow 재검증, self-hosted same-attempt attestation, read-only canonical pass record와 실제 workflow 배선을 검증한다. GitHub API와 provisioned Developer ID tag 실행 자체는 이 로컬 gate의 범위가 아니다.)
- CR6d 실제 AppKit IME·clipboard 연속성 스모크: `mise run macos-session-host-input-continuity-smoke` (CR6c와 같은 실제 recovery click 뒤, opt-in smoke에서만 system-global source를 한국어 2벌식으로 전환하고 HID event tap에 물리 key-code `CGEvent`를 보내 `한글` 조합·확정 callback과 PTY exact1을 확인한다. 실행 중 recovery된 Maru 창을 한 번 클릭해 25초 안에 system frontmost focus를 넘긴다. 이 자동화는 macOS Privacy & Security의 Accessibility에서 빌드된 Maru 테스트 앱에 event-post 권한을 사용자가 미리 허용한 전용 환경만 대상으로 하며, 권한이 없으면 source 전환 전에 `accessibility-unavailable` RED로 끝난다. original/selected source ID는 전환 전에 atomic record로 남기며 정상·RED·종료 또는 앱 강제 종료 뒤 parent helper가 복원한다. current가 제3 source이면 사용자 선택을 덮지 않고 실패한다. `NSPasteboard.general`의 구분 가능한 한 줄은 실제 Cmd+V `NSEvent`로 remote input에 exact1 전달하고, recovery 전 historical line은 exact1을 유지하며 historical OSC52는 새 process의 pasteboard sentinel을 바꾸지 않아야 한다. 실제 Quit 뒤 current source exact original, restore record 소멸, runtime 생존·controller/observer0·bounded cleanup까지 확인한다. stalled socket/backoff·장시간 soak·성능 완료를 뜻하지 않는다.)
- CR6d-v2b0 후보창 권위·게시 집중 gate: `mise exec -- zig build test-session-host-cr6d-ime-candidate-evidence` (Debug·ReleaseFast 각 11개에서 완전한 bounded window snapshot의 duplicate/cap+1, 신규 window ambiguity, Apple signing/PID identity drift, open→close lifecycle, PTY·commit·base-screen 불변, exact 5회 identity·geometry·fresh-ID 반복, AppKit→Quartz multi-display point-space 변환과 canonical artifact의 배타 게시·schema/byte-cap 거부를 검증한다. WindowServer inventory와 Screen Recording preflight를 잇는 제품 실행은 `mise exec -- zig build macos-session-host-input-continuity-smoke`가 소유하며, 이 focused gate만으로 v2b0b 실측이나 v2b1 단일-window capture 완료를 주장하지 않는다.)
- CR6d 앱 소유 후보창 자동 검증(2026-09-30 사용자 승인): Apple 소유 외부 창 경로는 유지한다. Maru 소유 창은 전체 inventory에서 요청 후 새 창이 하나뿐이고 layer 20·현재 앱 PID/서명일 때만 별도 경로로 검사한다. 단일 창 PNG를 저장하고 OCR로 세 개 이상의 한자 행 및 `한` 후보 글자를 확인한다. `maru.session-host-cr6d-ime-candidate-observation.v2`는 창 ID·PNG basename·SHA-256·크기·OCR 행 수를 결속한다. gate는 `tools/verify-ime-candidate-captures.swift`로 이미지를 다시 읽어 digest와 OCR을 독립 확인한다. 초기 준비 요청 1회는 판정에서 제외하고 이후 5회는 기존 fresh ID·동일 geometry·Escape 소멸·PTY/commit/screen 불변 조건을 그대로 요구한다. 구현·모델 검증과 실제 TCC 환경의 통과를 구분한다.
- signed baseline-A 제품 leaf 실행: `zig build macos-session-host-default-false-evidence macos-session-host-signed-app-quit-evidence -Dsession-host-signed-candidate-app=/절대경로/session-host-candidate-<버전>/Maru.app -Dsession-host-signed-candidate-dmg=/절대경로/session-host-candidate-<버전>/Maru-<버전>-universal.dmg -Dsession-host-signed-candidate-exe=/절대경로/session-host-candidate-<버전>/maru-session-host-<버전> -Dsession-host-default-false-test-uuid=<trusted UUID> -Dsession-host-signed-app-quit-test-uuid=<같은 trusted UUID> -Dsession-host-default-false-home=/절대경로/격리-root/default-false -Dsession-host-signed-app-quit-home=/절대경로/격리-root/signed-app-quit -Dsession-host-default-false-output=/절대경로/격리-root/default-false.json -Dsession-host-signed-app-quit-output=/절대경로/격리-root/signed-app-quit.json`. 격리 root는 caller가 새로 만든 mode `0700` empty directory이고 네 child pathname은 모두 absent여야 한다. 두 gate는 입력 app bundle의 main executable을 직접 실행하고 signed-app-quit은 같은 bundle의 CLI를 사용한다. 별도 ad-hoc app 재빌드나 checkout web asset fallback, 고정 `zig-out` HOME/leaf, ambient `/tmp` registry, 기존 pathname 삭제는 없다. 이 명령은 실제 Developer ID candidate·canonical UUID·격리 경로가 없으면 skip하지 않고 실패하며, leaf 실행만으로 GitHub provenance나 aggregate publication을 주장하지 않는다.
- bounded browser.executeScript WKWebView/socket smoke 실행: `mise run macos-browser-bounded-smoke` (`ReleaseSafe`; Debug의 byte-by-byte base64/JSON 비용이 16 MiB 운영 deadline을 왜곡하지 않게 제품 최적화에 가까운 빌드로 잰다. `MARU_WEB_PANEL=1`·test browser cap으로 `script-src 'none'`인 실 WKWebView에 소켓 요청을 보내 expression+Promise await+JSON args 성공, nested eval 차단, 고유 URL commit·실행 중 navigation 오류 분류, 구조화 strict JSON, persistent intrinsic 변조 방어, UTF-8 byte cap, typed error, depth 경계와 512 KiB inline/초과 chunk 전환·16 MiB 32-chunk 완료를 검증한다. `zig-out/maru-macos-app/app.summary.txt`의 11개 `browser_ctl_bounded_*` 필드가 모두 `true`이고 pump action>0·p95≤0.5ms·max≤1.0ms가 아니면 명령이 실패한다. GUI 눈검사는 필요 없다)
- Chromium 탭 제어 실측(W9b): `mise run macos-web-cdp-smoke` (앱을 **일반 모드**로 띄우고 셸 자리의 시험 대본이 pane 안의 에이전트처럼 `maru browser click`·`back`·`forward`·`reload` 를 부른다. 페이지가 진짜 클릭(`isTrusted`)을 받는지는 페이지가 시험 서버로 보내는 신호 요청으로, 이동은 `browser list` 의 주소 칸으로 본다 — Chromium 탭의 목록 제목은 아직 페이지 제목이 아니다. 덮인 요소는 누르지 않고 거절, 없는 요소는 not ok, 기록 끝의 앞으로는 not ok, 새로고침은 문서를 다시 받는다. W9b①b 의 snapshot·type·scroll·wait·hover·press 도 같은 대본이 본다(붙여넣기 키는 사용자 클립보드를 쓰므로 넣지 않는다). 확인 모달은 없다 — pane 의 호출은 사용자 탭에도 묻지 않고 통과한다(사용자 결정 2026-11-16, security §8.9). W9c③ 업로드(`w9c-upload`)도 묻지 않고 사본을 넣는다. W9d① 네트워크 기록(`w9d-network`)·W9d③ 요청 막기(`w9d-block` — 에이전트 탭의 규칙·막힌 이동의 `blocked:` 줄·기록의 `[blocked rule N …]`·`--blocked` 거르기·목록의 ⊘·엄격 모드·지우기)·W9d④ 가짜 응답(`w9d-mock` — 에이전트 탭의 API 가짜(JSON)·주 프레임 가짜와 navigate 의 `mocked:` 줄·기록의 `[mocked rule N …]`·`--mocked` 거르기·목록의 ▣·둘째 pane 이 묻지 않고 둔 규칙(같은 패턴은 바꾼다)·본문 파일·지우기)·W9e① 기기 흉내(`w9e-emulate` — 에이전트 탭의 폰 화면(`fit_scale`·◫·목록의 `emulating`·`browser click` 이 줄인 화면의 맞는 요소)·UA·언어·시간대(서버가 받은 머리·페이지)·위치(숨은 에이전트 탭은 보일 때까지 붙잡히고, 보이는 사용자 탭은 묻지 않고 에이전트 좌표)·`--get`·sidecar 를 죽인 뒤 재생 이동 앞의 흉내·지우기)·W9d② 응답 본문(`w9d-body` — 에이전트 탭의 기록·chunked·크기 넘침·글 아님·바이너리는 `--out` 만·0600·다른 사이트 쿠키 본문(UB1)·둘째 pane 의 본문 권한·철회로 ◉ 와 본문이 사라짐)의 철회는 앱 대본의 `revokegrants`(메뉴 「Revoke All」 과 같은 ABI)로 한다. 앱 창이 한 번 뜬다). 실제 CEF 의 네트워크 처리기 판정만: `zig-out/web-sidecar/maru-web-judge --network "$PWD/zig-out/web-sidecar" <빈 프로필 뿌리>`(`mise run web-sidecar` 뒤 — 갈래·헤더 켬/끔·리다이렉트·서비스 워커·쏟아짐·끄기, W9d② 응답 본문 `body-*` 까지 — 본문 판정만은 `--network-body`, 판정자 환경의 `MARU_WEB_TEST_BODY_LOG=1` 이면 sidecar 가 맞추기의 사건을 stderr 에 적는다; 그 밖의 sidecar 판정자·진단 변수 — `MARU_WEB_TEST_SW_NOTES=1`(서비스 워커 잇기의 까닭 줄만), `MARU_WEB_TEST_SW_LOSE=<글>`(응답 주소에 그 글이 든 서비스 워커 GET 응답을 표에 주지 않는다 — `--review-body-swcdp` 의 `v20n-r1h` 가 켠다), `MARU_WEB_SW_CDP=0`(서비스 워커 CDP 를 붙이지 않는다 — 끈 대조), 재검증 12 차의 대조 손잡이 `MARU_WEB_SW_WAIT=0`(새로 뜨는 워커를 멈춰 붙이지 않는다)·`MARU_WEB_SW_WAIT_FILTER=sw|swdw|none`·`MARU_WEB_SW_WAIT_STOPDETACH=0`·`MARU_WEB_SW_KEEP=0`(다녀간 출처를 붙여 두지 않는다)·`MARU_WEB_TEST_SW_NORELEASE`·`MARU_WEB_TEST_SW_NOREPLY`·`MARU_WEB_TEST_SW_PEND_MS`(`--review-body-swwait`), `MARU_WEB_TEST_CPU_PAINT`·`MARU_WEB_TEST_DEVTOOLS_STALE_MS`(그리기·DevTools 판정); 릴리스 판(hardened runtime) maru 는 앞머리 `MARU_WEB_TEST_`·`MARU_WEB_SW_` 의 변수를 모두 sidecar 에 넘기지 않는다 — W9d② 재검증 9 차, 13 차 LOW-H1: 12 차 손잡이 넷이 이름 목록 밖이라 넘어갔다 — sidecar 의 새 손잡이는 이 두 앞머리 아래에 둔다). W9d③ 요청 막기 판정만은 `--network-block`(탭 길의 홉마다 맞추기·사용자 이동 예외·서비스 워커 길의 탭 집합(공유 워커의 요청도 그 길 — `block-shw-*` 셋)·엄격 모드(기록 중 W9d② 가 멈춰 붙인 전용 워커도 — `block-strict-dedicated-worker-recording`)·재시작·비용 — 판정자 환경의 `MARU_WEB_TEST_BLOCK_LOG=1` 이면 sidecar 가 막기의 사건을 stderr 에 적는다), W9d③ 20 회 적대 검증의 판정은 `--review-block-v20a`(1–10 회차)·`--review-block-v20b`(11–20 회차 — 2 차 검증의 11–20 회차 `v20b2-*` 도)·`--review-block-v20a2`(2 차 검증 1–10 회차 — `V20A2_ONLY=strict,d2,sw,imp,canon` 으로 고른다; 셋 모두 `--network-block` 에는 들지 않는다). W9d④ 가짜 응답 판정만은 `--network-mock`(탭 길의 종류마다·문서·실행 출처·리다이렉트·CORS·쿠키 필터·no-store·막기가 이김·사용자 이동과 사람의 누름 예외·서비스·공유 워커 길과 preload·엄격·처리기 풀·본문 붙잡기와 창·재시작·비용, 적대 검증 고침 — 허락 밖 iframe 의 요청·사용자 이동 × 에이전트 DevTools 호출(막기 포함)·요청 없는 바꾸기 160 번; 판정자 손잡이 `MOCK_ONLY=port`·`fix4` 는 그 묶음만 — 판정자 환경의 `MARU_WEB_TEST_MOCK_LOG=1` 이면 sidecar 가 주 프레임 이동의 몸짓·예외 종류와 맺음을 stderr 에 적고, `MARU_WEB_TEST_MOCK_INJECT_SET_COOKIE=1` 은 시험 전용으로 모든 가짜에 `Set-Cookie` 를 실어 쿠키 필터를 잰다). W9e① 기기 흉내 판정만은 `--emulation`(화면 맞춤의 링 픽셀·resize 다시 셈·사용자 마우스와 W9b 누름의 좌표·스크린샷 크기·터치·미디어 지움·색각·UA 와 client hints 의 서버 머리·언어만·시간대·지속·첫 문서·덮지 않는 다른 사이트 iframe·DevTools 지킴·비용·**렌더러가 죽은 탭에서도 sidecar 가 살아 있음**·위치의 대신 허용과 되돌림·숨은 탭의 위치 요청 붙잡힘·사이트 묶기와 리다이렉트 홉·문서 없이 끊긴 홉(204)·maru 가 시작한 밖으로 가는 이동의 게이트(주소·뒤로·우클릭 메뉴·멈춤·시한·떠나기 확인·진행 중 이동·이동을 시작하지 않는 뒤로·`\` 주소·1 초 안전망 — host 로그의 차례로 단언하고 판 끝에 관찰자 재진입 0 줄)·페이지가 시작한 이동의 흉내 전용 세션 떼기(`emq` — 링크·`location`·사람의 누름·meta refresh·폼 POST·`replace`·`history.back()`·`go(-2)`·maru 의 이동이 데워진 렌더러에서 밖 문서에 흉내를 남기지 않음, 응답마다 뗀 차례(`detach resp`·「떼기 전에 커밋」 0), 에이전트 CDP 의 뒤로·같은 사이트의 탭 둘·302 로 떠남·느린 밖 응답·204·다운로드·곧 되돌아옴·지켜보기·가짜·본문 기록·길 바꿈·늦은 떼기·렌더러 죽음, 관측 서비스 워커·prefetch·막힌 문서; 판정자 손잡이 `EMQ_ONLY=1` 은 그 세션만, `EMQ_ITERS=N` 은 종류마다 판 수 — 기본 3)·같은 프로세스의 팝업·재시작 재생 — 판정자는 sidecar 에 `MARU_WEB_TEST_EMU_LOG=1` 을 주어 흉내의 CDP·위치·사이트 갈림을 프로필 뿌리의 `<시나리오>.host.log` 에 적게 한다). W9e② CPU·네트워크 조건(`emu-cpu*`·`emu-net-*`·`emu-cond-*` — 4 배 CPU 와 지움, 같은 렌더러에 남의 같은 사이트 iframe 이 들면 걸지 않음·곧 풂, 지연·offline 의 `navigator.onLine`(같은 프로세스의 사용자 iframe 까지)·렌더러가 죽은 동안의 풀기·사람의 누름·주인 프로세스 끝남)도 `--emulation` 끝에 돈다. W9e② 성능 trace 판정만은 `--trace`(`tr-*` — 보이는 탭의 기록·자동/요청 멈춤·gzip 조각·프레임 집합과 maru 의 거르기(같은 디렉터리의 `maru-web-trace-filter`), 숨은 탭의 focus 흉내, 사용자 탭 안의 같은 사이트 iframe 이면 통째 폐기와 대조, 브라우저에 하나, 사람의 누름 폐기, 탭 닫힘, maru 경유 `Tracing.*` 등의 거절, 10 초 trace 의 끝까지 시간(obs) — sidecar 에 `MARU_WEB_TEST_TRACE_LOG=1` 을 주어 trace 의 CDP·답·사건을 `<시나리오>.host.log` 에 적는다), `--w9e2a`(W9e② 적대 검증 1–10 회차 탐침 — `w9e2_probe_a.zig`, 환경 `W9E2A_ONLY=이름,…` 으로 고른다: 컴포지터만 쓰는 사용자 iframe 은 통째 폐기·제 컴포지터 애니메이션은 남김(`a1-scroll`·`a1-selfanim`), 기록 중 연 팝업·bfcache 되살림·iframe 을 자주 만드는 페이지의 헛폐기 없음(`a2-popup`·`a2-bfcache`·`a2-churn`), 굴림·IME·편집 명령·놓기의 사람 입력(`a3-inputs`), 화면이 바쁜 30 s 스크린샷 trace 의 자름(`a4-noise`), 기록 중 숨음(`a6-hide`), `blob:`·`data:` 로 바뀐 사용자 iframe 의 CPU 거절(`a7-blob`) 등 — 원본·남긴 trace 를 프로필 폴더에 남긴다), `--w9e2b`(W9e② 적대 검증 11–20 회차 탐침 — `w9e2_probe_b.zig`, 환경 `W9E2B_ONLY=이름,…`: 늦게 온 시작 답의 sidecar 죽음 — 주 스레드가 막힌 탭 trace(`b15-hang`, 멈춤 길이 `B15_JANK_MS` 기본 8000)·시작 답 전 사람 누름·abort(`b15-early`) 뒤 **다른 탭의 eval** 로 산 것을 본다(`kill 0` 은 좀비에도 0), 기록 내내 막힌 탭의 정직한 까닭(`b1-jank` — `mixed_content` 가 아니라 kept 또는 `renderer_unresponsive`), 다른 사이트 사용자 탭의 물려받는 출처 iframe 으로 CPU 를 거절하지 않고 제 문서를 `about:blank` 로 바꾼 같은 사이트 iframe·`data:` 는 거절(`b7-embeds`), 결과 칸·DevTools 우회·이동·조건·W9d 공유·연달아 trace 등). 두 탐침 모두 고른 이름이 틀렸거나 하나도 돌지 않으면 실패하고(`probe_select.zig`), 판 끝에 그 판의 host 로그 전체에서 DevTools 관찰자 재진입 「Check failed: !check_reentrancy」 가 0 줄인지 본다(`w9e2a-`·`w9e2b-no-observer-reentrancy`). 한 모드를 새로 지은 판정자로만 돌리려면 `MODE=--w9e2b mise run web-sidecar-judge-mode`(빌드가 실패하면 판정하지 않는다 — 옛 판정자의 빈 「통과」 를 막는다)
- 컨트롤 플레인 1g self-origin 실측: `mise run macos-control-self-origin-smoke` (앱을 **일반 모드**로 띄운다 — 스모크 모드는 셸을 고정 시험 셸로 바꾸므로 셸 자리에 시험 대본을 넣는다. 세션 유지·in-process 두 모드에서 pane 셸 직접·setsid 자식(Claude Code 모양)·새 process group 자식(Codex 모양)·셸이 쉬는 동안의 `&` 는 묻지 않고 통과하고(사용자 결정 2026-11-16 — 확인 모달 없음), 다른 작업이 foreground 인 동안의 `&`·pane 밖에서 pane 번호를 댄 호출은 거절되는지 본다. pane 셸은 login(1)이 HOME 을 실제 홈으로 되돌리므로 대본이 시험 홈을 직접 세운다 — 안 그러면 CLI 가 사용자의 maru 에 붙는다. 앱 창이 두 번 뜬다)
- macOS 배포용 .dmg 빌드: `mise run macos-dmg` (`macos-app-bundle`로 `Maru.app`을 ReleaseFast로 만든 뒤 codesign(Developer ID, hardened runtime, timestamp) → `dist/Maru-<버전>-arm64.dmg` 생성/서명 → `notarytool submit --wait`로 Apple 공증 → `stapler staple` → `spctl` 검증까지 한 번에 한다. arm64 단일 빌드이고 최소 macOS는 11.0(Big Sur, `build.zig`의 `default_target` os_version_min과 `MaruAppHost-Info.plist.in`의 `LSMinimumSystemVersion`을 함께 11.0으로 맞춘다). 제품 version은 `build.zig.zon`의 `.version` 하나가 소유하고 빌드가 생성 plist에 주입한다. release tag는 서명 전에 `zig build check-release-version -Drelease-tag=v<버전>`으로 exact 일치를 검증한다. **사전조건 두 가지**: ① 키체인에 Developer ID Application 인증서가 있어야 한다(서명 인증서 이름은 `-Dmacos-sign-identity=...` 또는 `MARU_SIGN_IDENTITY`로 준다 — 조직명·Team ID가 든 전체 이름은 저장소에 두지 않고, 키체인에 Developer ID 인증서가 하나뿐이면 기본 접두사만으로 찾힌다). ② 공증 자격증명을 notarytool 키체인 프로파일에 미리 저장해 둔다 — `xcrun notarytool store-credentials maru-notary --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_SPECIFIC_PASSWORD"`(프로파일 이름은 `-Dmacos-notary-profile=...`로 변경 가능). 앱 전용 암호 같은 비밀값은 빌드 스크립트·리포에 두지 않고 키체인 프로파일에만 있다. 산출물 `dist/`는 git에 커밋하지 않는다)
- macOS 배포용 **universal** .dmg 빌드: `mise run macos-dmg-universal` (= `sh tools/build-macos-universal-dmg.sh`. arm64 + x86_64를 각각 빌드해 `lipo`로 합친 universal `Maru.app`을 만들고, codesign → `.app` 공증+staple → `dist/Maru-<버전>-universal.dmg` 생성/서명 → dmg 공증+staple → `spctl` 검증까지 한 번에 한다. 검증 뒤에는 같은 실행의 app·DMG와 app main executable의 byte-identical frozen 사본을 `dist/session-host-candidate-<버전>/`에 배타 게시한다. 기존 candidate 디렉터리는 자동 덮어쓰지 않으므로 같은 버전을 다시 만들 때는 호출자가 이전 staging 산출물을 명시적으로 치워야 한다. Intel·Apple Silicon에서 모두 실행된다. 사전조건은 `macos-dmg`와 동일(키체인 Developer ID 인증서 + `maru-notary` 프로파일; `MARU_SIGN_IDENTITY`/`MARU_NOTARY_PROFILE`로 덮어쓰기). x86_64 cross 빌드의 SDK 통합은 `build.zig`가 처리한다. 배포·업데이트 전략 전체는 [배포·업데이트 전략](distribution.md)을 단일 출처로 둔다. 공증 2회라 `macos-dmg`보다 느리므로 평소 개발엔 arm64 `macos-dmg`를 쓴다)
- GitHub Release live publication source 계약 검사: `zig build check-github-release-publication` (`release.yml`이 local session-host live action을 exact 한 번 호출하고, 그 action이 candidate pinning → draft authoring → aggregate prepare/finalize → publication → cleanup 순서를 지키며 legacy writer·`--clobber`가 없고 `GH_TOKEN`을 필요한 세 단계에만 두는지 고정한다. 실제 GitHub Release를 만들지는 않는다.)
- session-host release workflow 권위 캡처 계약 검사: `zig build check-session-host-release-workflow` (`.github/workflows/release.yml`의 tag-only protected release job이 repository checkout 전에 runner-provided `gh`의 symlink-free canonical absolute path와 lowercase SHA-256을 exact step output으로 고정하는지 검사한다. `GITHUB_ENV`·checkout 뒤 PATH 재탐색·mutable Action ref를 거부하며, captured output의 validator 소비와 manifest/evidence publication은 후속 gate가 소유한다.)
- session-host live workflow step binding 집중 gate(macOS): `zig build test-session-host-release-adapter-live-workflow-binding` (§11.76의 여덟 `Invocation`만으로 exact step ID·직전 predecessor·product/local-action/validator-command identity를 유도하고, repository-local action 표기와 validator contract command exact match, inventory uniqueness 및 binding source 안의 별도 invocation inventory 0을 Debug·ReleaseFast에서 검증한다. 실제 `release.yml` argv/output/checkpoint 배선과 frozen signed U5 E2E는 후속 범위다.)
- session-host GitHub draft creation 권위 집중 gate: `zig build test-session-host-release-adapter-github-draft-creation` (trusted tag context와 pinned CLI/token/single deadline에서 exact repository draft mutation을 한 번 실행하고 nonzero release ID·tag·source·title·mutable state를 strict response로 결속한다. existing release 재사용·caller endpoint/method/field·재시도·`--clobber`를 허용하지 않으며, remote create 뒤 local 실패는 결속된 ID가 있으면 cleanup-required, 없으면 remote-state-unknown terminal 상태로 보존한다. evidence/manifest authoring과 publish는 후속 gate가 소유한다.)
- session-host post-draft candidate file 권위 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-files` (pre-draft `CandidateAttestation`의 held DMG/frozen authority를 raw pathname 재개방 없이 revalidate하고 move-only draft ID와 trusted context에 결속한다. attestation owner lifetime/copy, context/draft/path drift, pathname·digest mutation과 copied/pre-owned owner를 Debug·ReleaseFast에서 검증한다. Apple product·evidence/manifest authoring은 후속 gate가 소유한다.)
- session-host post-draft candidate Apple product 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-product` (move-only candidate files가 차용한 pre-draft attestation의 DMG/frozen 관측에서 DMG expected와 tag version을 유도해 기존 DMG/Apple authority를 실행하고, child 전후 attestation source revalidation과 DMG 내부 executable SHA↔held frozen SHA를 결속한다. exact shared deadline, copied/pre-owned owner, path/work alias, mutation·observer·digest mismatch와 allocation unwind를 Debug·ReleaseFast actual filesystem에서 검증한다. 실제 hdiutil residue는 DMG authority E2E, artifact attestation과 evidence authoring은 후속 gate가 소유한다.)
- session-host source tree 권위 집중 gate(macOS): `zig build test-session-host-release-adapter-github-source-tree` (trusted context의 source commit으로만 pinned `gh` Git commit-object request를 만들고 응답 commit/tree SHA를 final-address move-only owner에 결속한다. exact shared deadline, CLI/capture/context/response drift, output alias, copied/pre-owned owner와 allocation unwind를 Debug·ReleaseFast에서 검증한다. evidence/manifest authoring과 publication은 후속 gate가 소유한다.)
- session-host candidate evidence identity 집중 gate(macOS): `zig build test-session-host-release-adapter-candidate-evidence-identity` (trusted context, canonical UUID v4, revalidated candidate product와 GitHub source-tree owner에서 `evidence.Common`과 designated-requirement digest를 final-address storage로 유도한다. caller scalar 재조립, copied/pre-owned owner와 UUID/context/product/tree/path drift를 Debug·ReleaseFast에서 검증한다. A/B profile·predecessor·leaf 조립/publication은 후속 gate가 소유한다.)
- session-host predecessor evidence identity 집중 gate(macOS): `zig build test-session-host-release-adapter-predecessor-evidence-identity` (authenticated role-A manifest·held manifest file·authenticated downloaded asset set에서 release/tag/source 및 manifest·DMG·frozen executable digest를 fixed `evidence.Predecessor` storage로 유도한다. attestation subject↔manifest file, manifest asset role↔downloaded inode와 source를 compose/revalidation 때 교차검증하고 copied/pre-owned/alias owner, role/source/asset 교환·누락·mutation을 Debug·ReleaseFast actual filesystem에서 거부한다. upgrade leaf aggregate·manifest/draft publication과 frozen U5 제품 E2E는 후속 gate다.)
- macOS CoreText font shaping/raster smoke 실행: `mise run macos-coretext-smoke` (창이나 GPU 없이 CoreText font resolve, glyph run 생성, `RendererState -> RenderFrame` 준비 계약, 제품 후보 `coretext_raster.zig` wrapper와 smoke native bridge를 통한 `GlyphRasterFrame` byte 생성, CPU bitmap raster를 확인한다)
- macOS CoreText smoke 계약 테스트: `mise run test-macos-coretext-smoke`
- macOS glyph texture smoke 실행: `mise run macos-glyph-texture-smoke` (창 없이 CoreText CPU bitmap을 Metal texture에 업로드하고 readback한다)
- macOS glyph texture smoke 계약 테스트: `mise run test-macos-glyph-texture-smoke`
- macOS glyph text smoke 실행: `mise run macos-glyph-text-smoke` (CoreText glyph texture를 실제 AppKit/CAMetalLayer 창에서 shader sampling으로 그리고 readback한다. `zig-out/maru-macos-glyph-text-smoke/glyph-text-frame.ppm` screenshot artifact도 남긴다. 창이 너무 빨리 닫히면 `MARU_GLYPH_TEXT_SMOKE_MS`로 노출 시간을 ms 단위로 늘린다. 기본 1500ms, 상한 600000ms)
- macOS glyph text smoke 계약 테스트: `mise run test-macos-glyph-text-smoke`
- 테스트: `mise run test`
- E2E 테스트: `mise run e2e`
- 오라클 비교 테스트: `mise run oracle`
- 외부 오라클(opt-in, libvterm 필요): `mise run oracle-ext`
- 외부 오라클(opt-in, Ghostty libghostty-vt 필요): `mise run oracle-ghostty`
- 외부 오라클(opt-in, Alacritty Rust dumper 필요): `mise run oracle-alacritty`
- vttest 시각 적합성 점검(opt-in, 수동): `mise run vttest` (Maru 앱을 띄운다 — 그 안에서 `vttest`를 직접 실행해 시각 점검한다. `brew install vttest`. [VT 적합성 테스트](conformance-testing.md) 참조)
- 빠른 스트레스 테스트: `mise run stress`
- 긴 opt-in 스트레스 테스트: `mise run stress-soak`
- 성능 예산 측정: `mise run perf`
- macOS PTY opt-in 테스트: `mise run pty` (macOS `openpty` controlled command, SurfaceRuntime routing, resize, reader close/reap, bounded queue stress, 그리고 `$MARU_INTERACTIVE_SHELL` 또는 `$SHELL`을 `-i`로 실행하는 interactive shell smoke를 검증한다. interactive shell smoke는 `tests/artifacts/integration/pty/interactive-shell.*` raw/screen/snapshot/summary artifact를 남기지만, 사용자 dotfile/prompt escape 영향을 받으므로 기본 `mise run check`에는 넣지 않는다)
- maru terminfo 검증(opt-in): `mise run terminfo-check` (`terminfo/`를 수정할 때 실행한다 — 컴파일 클린, Sync 2026 round-trip, Tc를 확인한다)
- maru terminfo 설치(opt-in): `mise run install-terminfo` (`~/.terminfo`에 설치한다, sudo 불필요. 설치 후 config에 `term = "xterm-maru"`를 쓴다)
- `maru ssh` 전파 smoke(opt-in): `mise run ssh-smoke` (`ssh localhost` 경유 — sshd/키가 없으면 skip한다. 먼저 `mise run build`가 필요하다)
- 포맷: `mise run fmt`
- 포맷 검사(변경 없이): `mise run fmt-check`
- perf 하네스 컴파일 검사: `mise run check-perf-compile` — `check`가 건다. `tools/perf/core.zig`를 **ReleaseFast로 컴파일만** 한다(실행은 `mise run perf`, 수십 초라 `check` 밖). 안 걸면 하네스가 부르는 제품 함수의 시그니처가 바뀌어도 로컬 `check`가 초록이고 CI의 `core performance budget`에서야 깨진다(실측 2026-09-14). **ReleaseFast인 이유**: 하네스 `main`의 Debug 거부가 comptime 분기라 Debug에서는 벤치 코드가 dead code가 되어 **분석조차 되지 않는다** — 존재하지 않는 함수를 불러도 초록이다(게이트를 처음 Debug로 만들고 일부러 깨뜨려 확인했다).
- facade import 경계 검사: `mise run check-boundaries` — 이 집계 step 은 boundary 테스트를 **Debug 로만** 돈다(예외 하나: `tests/boundary/imports.zig` 는 ReleaseSafe — 84개 판정자가 소스 트리를 걷고 스캔해 실행이 시간의 본체라 로컬 Debug 40초 → 7초, 안전 검사는 유지되고 제품 코드를 컴파일하지 않는다). **CI 는 이 step 을 인덱스 샤드 넷으로 나눠 병렬로 돈다**: `zig build check-boundaries -Dboundary-shard=i/4` 는 등록된 의존 목록을 인덱스 mod 4 로 골라 자기 몫만 돌고 `check-boundaries shard i/4: K of T steps` 한 줄을 찍으며, 전체는 `check-boundaries-all` 로 남는다. 옵션 없는 로컬 실행은 전체다. 워크플로의 `check-boundaries` 는 샤드 넷의 결론을 모으고 K 의 합이 T 와 같은지 다시 세는 집계 잡이다(아티팩트별 실행이 stderr 잠금으로 직렬이라 웜 캐시에서도 로컬 258초가 바닥이었다, 2026-09-06). 등록 68개 중 33개가 optimize 루프 안에서 두 모드로 링크되던 것을 Debug 하나로 걸렀다(2026-08-17). **적어만 둔 이 규칙은 샜다** — 2026-09-25 에 세어 보니 루프 안 등록 38개가 두 모드로 붙어 있어, 소스를 세는 판정자 20개를 다시 거르고 `tests/boundary/boundary_debug_only.zig` 가 되돌아감을 실패로 만든다(check-boundaries 624 → 586 스텝). 예외는 제품을 import 해 동작을 돌리고 **모든 OS 에 등록되는** release adapter 테스트 하나(`live_workflow_aggregate_event`)로, CI 의 이 step(ubuntu)에서 실제로 ReleaseFast 로 돌아 PR 에서 그 사본이 도는 유일한 자리라 두 모드를 유지한다(그 판정자의 목록). **macOS 전용 동작 테스트 17개는 예외가 아니다**(2026-09-30 정정) — 처음엔 같은 이유로 남겼지만 CI 의 이 step 은 ubuntu 라 거기엔 처음부터 없었고, 두 모드 사본은 개발자 로컬 macOS 에서만 돌았다(로컬 실측 ReleaseFast 컴파일 합 120초). 그래서 Debug 로 걸렀고(로컬 macOS check-boundaries 611 → 577 스텝, CI 는 불변), ReleaseFast 사본은 각자의 전용 스텝과 수동 ReleaseFast 잡에 남아 있다. boundary 테스트는 46개 중 44개가 소스 파일을 문자열로 읽어 선언·caller 수를 세고 `maru` 를 import 하는 것이 0개라 최적화 모드가 결과를 바꾸지 않는다. 실측으로 `check` job 14분이 사실상 이 step 하나(13분 35초)였다. 충돌 마커 검사는 최상위 `.gitignore` read-only 외부 체크아웃 `references/`와 알려진 생성물·의존성 트리를 훑지 않는다. 개별 집중 gate(`test-session-host-*`)의 "Debug·ReleaseFast runtime N+boundary 1" 계약은 그대로이므로, 그 gate 를 직접 부르면 ReleaseFast boundary 도 돈다.
- 헥사고날 전환 측정: `mise run hexagonal-metrics` — 기능 파일에 남은 `*AppSession`·전역 `var`·서로 import하는 쌍을 단계별로 센다. 게이트가 아니라 [전환 계획](plans/hexagonal-architecture.md)의 진행을 재는 도구다. `zig run tools/hexagonal_metrics.zig -- <저장소 루트> <날짜>`로 다른 체크아웃이나 기간도 잰다.
- external source digest 갱신: `mise run update-boundary-digest` — `check-boundaries`의 external reflection inventory는 대상 파일의 **비-test 토큰 전체**를 SHA-256으로 잠근다. 그래서 그 파일(특히 `app_session.zig`)을 건드리는 거의 모든 PR이 `tests/boundary/external_source_digests.zig`의 digest 한 줄을 다시 써야 하고, main이 같은 파일을 건드리면 **리베이스마다 또** 써야 한다. 이 태스크가 그 손작업만 없앤다(실패 메시지의 해시를 눈으로 옮겨 적을 필요가 없다). **`@field` 사이트 수(`count`)가 바뀌면 갱신을 거부하고 멈춘다** — 그건 digest 이동이 아니라 반사 접근 자체가 늘거나 준 것이고, 이 게이트가 잡으려는 바로 그 신호이기 때문이다. 갱신 뒤에는 그 파일의 관행대로 **사유 주석 한 줄**을 직접 남긴다(도구가 사유를 지어내지 않는다).
- config 문서 ↔ 로더 키 대조: `mise run check-config-docs`(문서가 실재하지 않는 키를 광고하는지 — [config 스키마](config-schema.md#문서--키-양방향-게이트))
- 문서 간 링크·절 참조 검사: `mise run check-doc-links` — 셋을 본다. ⑴ 링크 대상 파일 존재, ⑵ **`#절-앵커`가 그 문서 헤딩에서 실제로 생성되는지**, ⑶ **`foo.md §4.2`처럼 절 번호로 가리킨 참조가 실재하는지**(문서뿐 아니라 `src/`·`tests/`의 주석도 훑는다). 계약 문서를 여러 파일로 가르면 파일은 그대로 있고 절만 옮겨가므로, 파일 존재만 보는 검사는 통과하는데 링크는 죽는다(실측: 분할 한 번에 앵커 8건·절 참조 12건). 절을 다는 형식은 헤딩(`## 3.`)·볼드 문단(`**9.5.1 — …**`)·목록 라벨(`7. **(§9.7) …**`) 셋을 모두 인정하고, 참조는 파일명 **바로 뒤**의 §만 본다(사이에 문장이 끼면 진입점 참조다). 번호 절 체계가 없는 문서로의 `§N`은 판정하지 않는다 — 그건 줄 번호를 §로 쓴 표기 오용이라 이 게이트가 다룰 종류가 아니다. 아직 고칠 수 없는 기존 위반은 `tests/doc_links/links.zig`의 `known_broken`·`known_broken_sections`에 **사유와 해소 조건을 적어** 등재하고, 그 목록은 비우는 것이 목표다.
- 에이전트 스킬 플러그인 ↔ CLI 동기화: `zig build test-plugin-skill`(`mise run test` 에 포함 — 새 태스크가 아니다). `plugins/maru-browser/` 의 모든 `.md` 에서 `maru browser …` 예시를 뽑아 **진짜 파서**에 넣고(한 번짜리 CLI 가 보내기 전에 거절하는 꼴 — `--out` 없는 screenshot — 도 위반, 도움말 예시는 전역·한 명령 `--help` 만), `maru browser --help` 의 모든 명령이 스킬에 언급됐는지, 스킬 점검의 `grep '^  open '` 이 help 에 한 줄 맞는지, 링크·매니페스트(`.claude-plugin/marketplace.json`·`plugin.json`)가 맞는지, SKILL.md 의 규칙 구역이 표지·중립 낱말을 지키고 실제 `maru mcp` `initialize` 의 `instructions` 맨 앞에 바이트 그대로 실리는지, 어디서도 「your tab」 을 쓰지 않는지 본다. 그 구역은 빌드 때 바이너리에 심기므로 스킬 글만 고쳐도 `maru` 가 바뀐다. `browser_help` 나 파서를 바꾼 PR 도 이것이 깨질 수 있다 — 스킬 글을 같은 PR 에서 고친다. 플러그인 폴더를 고쳤으면 ① `plugin.json` 의 `version` 을 올리고(CI `check` 잡의 `tools/ci/plugin-version-bump.sh` 가 막는다 — 자기 시험은 `sh tools/ci/plugin-version-bump.test.sh`) ② 로컬에 Claude Code 가 있으면 `claude plugin validate --strict .` 와 `claude plugin validate --strict plugins/maru-browser` 를 돌려 결과를 PR 에 적는다(외부 CLI 라 CI 밖). 설계는 [control-plane-browser.md §9.6.3](control-plane-browser.md#963-에이전트-스킬-플러그인maru-browser).
- 문서 → **코드** 좌표 검사: `mise run check-doc-line-refs` — 문서가 `` `심볼`(파일.zig:1234) ``로 코드를 지목한 자리가 아직 그 심볼을 가리키는지 본다(위 게이트가 문서 **사이**를 보는 것과 짝). 좌표는 손으로 관리하는데 코드는 자라므로 조용히 썩는다 — 2026-08-29 전수 대조에서 41건이 어긋나 있었고 최대 3,911줄 차이였다(원인 대부분은 `app_session.zig` 분해). **오탐이 이 게이트의 본체다**: 넓게 잡으면 곧바로 1,500건이 나오는데 대부분 거짓이라(문서가 사라진 것을 일부러 적고, 외부 API와 비교 대상 프로젝트 경로를 인용한다), ⑴ 심볼과 좌표가 40바이트 안에 붙어 있고 ⑵ 파일이 유일하게 풀리며 ⑶ 그 파일에서 정의가 **정확히 하나**일 때만 판정한다. 지금 지키는 인용은 8건이고 그 수를 테스트가 못 박는다 — 인용이 조용히 사라져 게이트 범위가 줄어드는 것을 막는다. 허용 오차는 ±25줄.
- session-host profile-aware live release workflow source gate: `zig build check-session-host-release-live-workflow` — 실제 `release.yml`과 repository-local composite action의 exact 여덟 stage order, trusted CLI/Zig handoff, fixed 제품 executable, 최소 credential, 기존 publish writer 0, command별 closed argv와 profile-aware candidate/authored bundle 소비를 검사한다. source gate이며 실제 GitHub composite runner, GitHub/Apple release 성공이나 upgrade-B U5 완료 증거는 아니다. child 실행은 별도 candidate-inputs/command actual-process gate가 소유한다.
- 아이콘 SVG→coverage 재생성 동기 검사(opt-in): `mise run icons:check` (로컬에 `rsvg-convert`와 Python Pillow 필요; 기본 `check`는 외부 도구 없이 SVG SHA-256 manifest와 C/Zig registry를 검사)
- macOS AppSession 탐색기 성능 artifact gate: `mise run macos-file-explorer-perf` (전용 AppSession test 1개, 16,384 rows/1,000 events; Ubuntu에서는 skip되므로 별도 macOS PR CI job이 실행)
- 전체 확인: `mise run check`
- Zig 테스트 직접 실행: `zig build test`
- 세션 기본 전환 G1 config provenance 집중 gate: `zig build test-session-host-config-provenance`. Debug·ReleaseFast마다
  config aggregate carrier 2개와 loader provenance 2개, source boundary 1개를 exact-count한다. loader 행은 마지막 적용
  가능한 occurrence의 `absent | explicit_valid | explicit_invalid`, schema bool parser 단일 소유, foreign/current OS
  suffix 순서, 실제 파일의 missing/readable/unreadable/정확히 1 MiB/1 MiB+1을 검증한다. boundary는 G2 전 product
  consumer가 0이고 파일 write·notice·bootstrap이 시작되지 않았음을 고정한다.

- 영속 세션 호스트 CR0b connection incident gate: `zig build test-session-host-cr0b`. CR3b R1 gate를 상속하고 dependency-neutral `ConnectionIncident`의 exact 208-byte canonical payload, 256-byte envelope/32 KiB record storage 산술, closed `SourceSite`와 CR0a decision, host identity/outbound 결속, 120 detail+7 named+고정 other aggregation, repeat aggregate, digest 손상 거부, final-address service의 실제 fork-before-lock 거부와 동시 sequence 유일성·pending bitmap을 Debug·ReleaseFast에서 binding contract 6개+poison publication contract 7개+service transaction substrate 5개+Client incident operation prerequisite 5개+HostPool publication 11개+ClientSlot binding 7개+managed public caller 2개(capture 밖에서 끊긴 연결의 늦은 게시 1개 포함)+prepared execution caller 1개+registered-operation deferred caller 1개+allocator callback deferred caller 1개+actual read-event pump caller 1개+actual outbound-RPC ambiguity caller 1개+callDecoded 선행 ingest caller 1개+admin RPC spawn·callUntil caller 각 1개+mutation 송신·read pump 구간 송신 caller 각 1개+AppSession named publication 5개(root/import sentinel 3개 포함 실제 8회)+GUI bootstrap 3개와 ABI prerequisite 3개(root/import sentinel 3개 포함 실제 9회)+daemon bootstrap prerequisite 1개+core component 20개+writer handoff component 11개+secure storage component 6개+runtime component 7개+boundary 1개로 exact-count한다. binding contract는 `Client -> ClientSlot -> HostAdapter -> HostPool` 방향의 pointer-free DTO와 closed lifecycle만 소유한다. storage는 strict detail/aggregate filename, 0700 current-uid directory, 0600 no-follow exclusive file, byte-exact idempotence와 1 MiB oldest-first prune를 닫는다. runtime component는 daemon process bootstrap의 canonical process identity, final-address heap owner, exact 한 writer, nonblocking wake, clean `joined|detached`, writer/clock/poll 실패의 `degraded_joined|degraded_detached`, process-monotonic 200 ms timeout과 detached backing 보존을 고정한다. Client binding은 두 actual product entrypoint가 공유하는 publication leaf가 HostPool capacity prepare 뒤 final Client address를 봉인하고 no-fail map publication하는 순서를 검증한다. 여섯 번째 gate는 process publisher 7개+최초/repeat suffix 10개+managed caller 전환 11개+GUI/daemon runtime 5개+subprocess proof-loss 4개+boundary 1개를 추가해 first-reason incident suffix를 닫는다.
- CR0b composite prerequisite는 위 gate 안에서 실제 Client operation·publisher lease·service mutex를 조합한 first/repeat 6개를 Debug·ReleaseFast exact-count한다. 별도 reconnect admission owner prerequisite 2개는 fixed-cap 64 inline row에서 first reconnect event의 exact-once admit/consume과 repeat·no-retry mutation 0을 검증한다. app-process publication owner가 first preflight→publication→Client terminalization→fd close→admit suffix를 유일하게 조합하며 repeat는 admission을 늘리지 않는다. 실제 scheduler consumer는 후속 gate 범위다. publisher exhaustion은 일반 aggregate에서 parent/child가 명시적으로 skip되고, canonical child artifact를 주입하는 전용 runner에서 authority 7개와 child 1개를 실행한다. 이 prerequisite만으로 suffix 10개와 scheduler consumer 완료를 뜻하지 않는다.
- CR0b GUI incident owner prerequisite 4개, managed public poison caller 2개와 prepared execution·registered-operation·allocator callback deferred·actual read-event pump·actual outbound-RPC ambiguity·callDecoded 선행 ingest·admin RPC spawn·admin RPC callUntil·mutation 송신·read pump 구간 송신 caller 각 1개는 module-static final-address app-global owner가 heap-pinned runtime과 inline registry를 exact once 설치하고 canonical coordinator를 호출함을 검증한다. caller 1은 closed reason/source/controller generation을 owner clock과 registered Client pin 아래 canonical `IncidentInput`으로 투영해 first/repeat, terminalization·fd close·reconnect admission을 닫는다. caller 2는 actual generation RPC가 operation 전 sealed timestamp를 받고 operation-held 실패에는 stack-local reason만 남긴 뒤 operation release 후 같은 publication port로 first suffix를 수행한다. caller 4는 같은 transaction의 checked allocator callback에서 public fence를 재진입하지 않고 `client_cleanup` source와 reason만 caller-final capture에 기록하며 caller 2 unwind 뒤 같은 suffix를 수행한다. caller 5는 actual generation `pumpDelta`의 첫 event/screen read 전에 capture를 결속하고 `client_read` source, 별도 reason presence, exact reason을 남긴 뒤 event/batch reservation·allocator scope·read callback 전체 unwind 후 같은 suffix를 수행한다. caller 6은 actual generation `resize`가 pre-existing pending outbound를 nonblocking socket에 부분 전송한 뒤 `EAGAIN`으로 ambiguity를 확정하고, operation-held snapshot에 partial offset/length·남은 queue bytes를 봉인한 뒤 unwind 후 같은 suffix를 수행한다. caller 7은 actual generation `refreshObservation`이 `callDecoded`의 선행 ingest에서 partial frame 뒤 EOF를 먼저 만나도 caller 5와 같은 `client_read` capture로 `frame_malformed` incident와 reconnect admission을 남김을 검증한다. caller 8·9는 blocking admin RPC(`runtime.spawn_full`, 복구 세션 활성화의 `host.info`·`runtime.get`)가 응답을 읽다 partial frame 뒤 EOF를 만나도 `ClientCallPoisonCapture`로 사유만 받고, ClientSlot operation이 풀린 뒤 `client_response` incident와 reconnect admission을 게시함을 검증한다. caller 10은 peer가 완전히 닫힌 연결에서 직접 송신과 큐를 거친 송신이 frame write EPIPE를 만나도 `ClientCallPoisonCapture`(`client_write`)로 `outbound_write_ambiguous` incident와 reconnect admission을 남기고 원래 오류를 돌려줌을 검증하고, caller 11은 같은 송신 EPIPE가 `pumpDelta` 안(resync 송신)에서 나도 read pump capture가 받아 게시함을 검증한다. caller 12는 어느 capture도 받지 못한 끊김을 앱 전역 재접속 tick이 latch된 사유로 뒤늦게 게시함을 검증한다. 실제 scheduler consumer는 아직 완료 증거가 아니다. allocator/create 실패는 whole owner pristine으로 rollback한 뒤 같은 owner를 재사용하며, active lease 종료는 즉시 실패 뒤 release·retry joined와 200 ms deadline의 detached backing 보존을 각각 실행한다. AppHost의 실제 termination 순서와 전체 outcome matrix를 닫는 bootstrap 5 완료 증거도 아니다. 실제 AppSession current-first, restore-first→current, multi-window 제품 entrypoint 3개와 조기·foreign ABI 거부 뒤 joined/replay, runtime failure의 degraded/replay, active-lease timeout detached/replay prerequisite 3개는 별도 GUI gate가 실행한다. joined prerequisite는 실제 AppSession init/deinit과 owned HostAdapter/Client pool을 함께 사용하며 live session, residual runtime, reservation, close operation, close sweep 각각에서 backend graph와 incident latch를 보존한 뒤 canonical settlement로 수렴한다.
- CR0b managed caller 2·3·4·5·6·7·8·9·10·11 exact 각 1은 app-process owner가 bootstrap 뒤 게시하고 termination admission 전에 revoke하는 process-sealed publication port를 actual generation failure ingress에 연결한다. caller 2는 prepared execution의 operation 전 timestamp receipt, operation pin 아래 stack-local poison capture와 pointer-free handoff, operation release 뒤 canonical publication/terminalization 순서를 실제 socket EOF로 실행한다. caller 3은 event take registered operation 전 timestamp receipt를 받고 operation 안 corruption을 reason/fd mutation 없이 caller-final capture에 기록한 뒤, operation 반환 후 같은 canonical port로 게시한다. caller 4는 actual response allocation의 checked allocator callback이 `Client.poison(.local_resource_exhausted)`을 호출해 `client_cleanup` source를 capture하고, callback 중 mutation 0과 caller 2 unwind 뒤 exact 한 canonical publication을 검증한다. caller 5는 actual `pumpDelta` 전체 read 구간이 public mutation fence 아래 socket EOF를 별도 presence+exact reason으로 capture하고, event/batch/allocator/callback unwind 뒤 `client_read` incident를 게시한다. caller 6은 actual `resize`의 pre-existing outbound partial write/EAGAIN을 held operation에서 `client_response` handoff로 봉인하고, operation release 뒤 partial snapshot을 보존한 canonical incident를 게시한다. caller 7은 `callDecoded`가 request 전에 RX를 옮기는 선행 ingest 구간에만 caller 5의 read capture를 결속하고, 그 구간에서 확정된 EOF·partial frame을 ingest unwind 뒤 `client_read` incident로 게시한다. caller 8·9는 prepared execution capture도 read pump capture도 없는 plain `Client.call`/`callUntil` admin RPC를 `ClientSlot.callCurrent*WithAdminPoisonCapture`의 operation 안에서만 `ClientCallPoisonCapture`로 감싼다. `Client.poison`(blocking)과 `poisonWithOps`(deadline)가 같은 capture를 확인하고, 다른 Client의 poison은 가로채지 않는다. attachment가 없을 수 있어 controller generation은 0으로 게시한다. caller 10은 lease를 쥔 mutation 송신의 `poisonWhilePreparedExecutionHeld`가 read pump capture와 client call capture를 차례로 확인하게 하고, read pump 구간 밖의 송신 입구 셋이 operation 밖에서 `client_write` capture를 걸어 송신 뒤 게시한다. 다른 capture가 이미 걸려 있거나 port가 없으면 걸지 않고 옛 동작대로 송신한다. attachment/runtime/allocator에 publisher·registry·incident runtime pointer를 저장하거나 managed reason-only poison으로 fallback하지 않는다. actual scheduler consumer는 후속 gate 범위다.
- 영속 세션 호스트 CR1 scheduler admission gate: `zig build test-session-host-cr1`. CR0b gate를 상속하고 Debug·ReleaseFast마다 production-type scheduler 4개와 boundary 1개를
  exact-count한다. bounded semantic stream 오류의 closed stream scope·usable transport와 admission 0, 상속한 actual partial read+write admission의 sealed dispatch
  schedule exact once, writer `degraded` 뒤 disk wait/retry 0, `scheduled|retry_later|discarded_stale` closed transition과 copy/replay/
  wrong-thread 거부를 검증한다. CR1은 socket connect, adapter 교체, runtime generation publish, workspace write를 하지 않으며 실제
  reconnect 성공은 CR4 증거가 아니다.
- 영속 세션 호스트 CR2a generation extraction gate: `zig build test-session-host-cr2a`. CR1 gate를 상속하고 Debug·ReleaseFast마다
  `RemoteGeneration` production-type 2개와 source boundary 1개를 exact-count한다. generation-owned field 12개, stable-shell
  field exclusion, Debug/ReleaseFast nested 정렬 증가 exact 16바이트(4,096 runtime에서 64 KiB)와
  잔류 owner의 closed inventory, distinct-value extraction/deinit parity를 검증한다. 이 gate는 stable proxy, ordered `InputOwner`,
  `PreparedReconnect`, 제품 generation 교체 또는 실제 socket reconnect를 포함하지 않는다.
- 영속 세션 호스트 CR2b stable screen proxy gate: `zig build test-session-host-cr2b`. CR2a gate를 상속하고 Debug·ReleaseFast마다
  `StableScreenSource` 6개, actual `RemoteRuntime` wiring 1개와 source boundary 1개를 exact-count한다. bounded unavailable marker, stable
  `ScreenSource.ctx`, exact pinned-target unlock, nested lock 선행 거부, writer-pending 뒤 late-reader 차단, checked generation
  zero/stale/skip/max 및 copied/foreign writer 거부, render 임계구역/publish wait count·total·max 계측, destroy-vs-borrow drain과 actual `RemoteRuntime`
  attach/detach/deinit sole wiring을 검증한다. 이 gate는
  fake target publish까지만 소유하며 실제 reconnect socket/`PreparedReconnect`와 old `RemoteGeneration` 교체·reclaim은 CR2e/CR4다.
- 영속 세션 호스트 CR2c input owner facade gate: `zig build test-session-host-cr2c`. CR2b gate를 상속하고 Debug·ReleaseFast마다
  neutral `InputOwner` 3개, `TermRuntimeBackend` opaque-handle 결속 1개, local parity 1개(root/import sentinel 7개 포함
  app artifact 실제 12회), remote parity 1개와 source boundary 1개를
  exact-count한다. 기존 blocking/nonblocking/core-command leaf의 성공·오류·partial progress를 그대로 전달하며,
  제품 facade caller 0을 유지한다. queue/epoch/sequence/paused paste storage 이동과 Window/reconnect 보존은 CR2d 이후 범위다.
- 영속 세션 호스트 CR2d1 remote input queue gate: `zig build test-session-host-cr2d1`. CR2c gate를 상속하고
  `InputOwner.enqueueBatch`의 local `caller_owned`와 remote `backend_owned`, paste·IME 확정·OSC52 closed kind,
  nonzero epoch/checked sequence, IME commit+replay atomic append, LF→CR, cap/OOM/exhaustion mutation 0, blocked-wire retained
  queue와 ordered drain golden trace, remote AppSession queue 0을 Debug·ReleaseFast에서 InputOwner 2개+local 1개(root/import sentinel 7개 포함
  app artifact 실제 10회), remote backend 1개, RemoteRuntime 1개, AppSession routing 1개(root/import sentinel 3개 포함
  실제 4회), source boundary 1개로 exact-count한다. key/control merge, event cursor,
  cross-Window transfer와 reconnect `PausedPaste`는 CR2d2~d4/CR2e 범위다.
- 영속 세션 호스트 CR2d2 ordered key/control gate: `zig build test-session-host-cr2d2`. CR2d1을 상속하고
  remote blocking key·paste-family batch·scroll-to-bottom·core-command를 closed six-kind stable transcript의 같은
  epoch/checked sequence로 합친다. blocked-wire golden physical order, byte/control record 순차 retire,
  sequence exhaustion mutation 0과 control transcript drift의 wire 전 거부를 RemoteRuntime 2개와 source boundary 1개로
  Debug·ReleaseFast exact-count한다.
  event cursor, Window 이동·close, reconnect sealing은 CR2d3~d4/CR2e 범위다.
- 영속 세션 호스트 CR2d3 stable event cursor gate: `zig build test-session-host-cr2d3`. CR2d2를 상속하고 stable shell의
  observer-generation baseline, BEL/OSC52 exact-once cursor, write prepare/commit retry와 AppSession Window-local cursor 0을
  Debug·ReleaseFast에서 cursor 2개+RemoteRuntime 1개+실제 AppSession routing 3개(root sentinel 포함 actual 6)+boundary 1개로
  exact-count한다. cross-Window move/close parity는 CR2d4 범위다.
- 영속 세션 호스트 CR2d4 cross-Window stable state gate: `zig build test-session-host-cr2d4`. CR2d3을 상속하고
  remote Term의 옛 Window paste transfer 제거와 실제 workspace move/source close·full-window merge parity를
  AppSession 2개(root/import sentinel 3개 포함 actual 5)+boundary 1개로 Debug·ReleaseFast exact-count한다.
  local caller-owned queue transfer는 유지하며 reconnect publish/reclaim은 CR2e 범위다.
- 영속 세션 호스트 CR2e-a reconnect reducer gate: `zig build test-session-host-cr2e-a`. CR2d4를 상속하고
  pointer-free `ReconnectReducer`의 job/runtime/local/mutation/close 상태, clean·ambiguous precommit 실패,
  controller evidence 없는 publish 거부, frozen retry reservation, exact terminal summary와 close 경쟁을
  reducer 5개+boundary 1개로 Debug·ReleaseFast exact-count한다. 제품 caller는 0이며 mutation sealing,
  `PausedPaste`, generation slot, 실제 `PreparedReconnect`와 executor parity는 CR2e-b~e 범위다.
- 영속 세션 호스트 CR2e-b mutation sealing gate: `zig build test-session-host-cr2e-b`. CR2e-a를 상속하고
  final-address owner-thread mutation lease 64개의 sealing/drain/replay 거부, kind별 paused metadata, paste당 1 MiB·runtime당
  1개·app-global 8 MiB atomic budget, `Clock.boot` 10분 TTL, resend staging 포함 peak accounting과
  `std.crypto.secureZero` 기반 prepared staging deinit/discard/expiry cleanup을 substrate 4개+boundary 1개로 Debug·ReleaseFast
  exact-count한다. 제품 caller와 실제 stable queue splice는 0이며 CR2e-c~e 전에는 reconnect 제품 동작 완료가 아니다.
- 영속 세션 호스트 CR2e-c generation slot gate: `zig build test-session-host-cr2e-c`. CR2e-b를 상속하고 stable shell의
  최초 inline node와 reconnect별 heap node가 같은 payload를 보존하는 final-address 저장소, current→retiring→tombstone/reclaimed,
  retiring 1개 backoff, inline/heap final-address payload 초기화, allocator OOM/empty·owned abort의 current 보존,
  copied/stale/cross-slot authority 거부를 4개+boundary 1개로
  Debug·ReleaseFast에서 검증한다. 실제 `RemoteGeneration` prepare/publish/destructor 제품 배선과 app-global byte/count budget은
  CR2e-d/e 범위다.
- 영속 세션 호스트 CR2e-d prepared reconnect gate: `zig build test-session-host-cr2e-d`. CR2e-c를 상속하고 실제
  `RemoteGeneration`을 inline/heap node final address에서 초기화하는 `PreparedReconnect`, stable screen writer gate 안의
  slot current+screen target 동시 publish, old generation in-place exact-one destructor, abort/current 보존과 allocator
  fail-index, copied/stale token 거부를 제품 owner 4개+boundary 1개로 Debug·ReleaseFast에서 검증한다. 기존
  `RemoteRuntime.generation` 호출 전체의 slot accessor 전환, reducer Decision executor parity, close 경쟁, app-global
  candidate/retiring count·byte budget과 peak RSS artifact는 CR2e-e 범위이며 executor caller는 아직 0이므로 CR2e 전체 완료나
  제품 reconnect publish를 뜻하지 않는다.
- 영속 세션 호스트 CR2e-e1 runtime generation access gate: `zig build test-session-host-cr2e-e1`. CR2e-d를 상속하고
  `RemoteRuntime` 내부 세대 접근의 단일 current accessor, `RemoteTermBackend`의 목적별 narrow facade, RPC pre-decode callback의
  attachment→generation→runtime `@fieldParentPtr` 역산 0을 runtime 2개+boundary 1개로 Debug·ReleaseFast exact-count한다.
  이 gate는 slot 저장소를 활성화하기 위한 물리적 선행 조건이다. 실제 slot-backed initial/current 전환과 reducer executor parity는
  CR2e-e2, close/mixed outcome과 app-global budget·peak RSS는 CR2e-e3 범위이므로 e1만으로 CR2e 완료나 제품 reconnect를 뜻하지 않는다.
- 영속 세션 호스트 CR2e-e2a product slot gate: `zig build test-session-host-cr2e-e2a`. CR2e-e1을 상속하고
  제품 `RemoteRuntime`의 최초/current 저장소를 actual `GenerationSlot(RemoteGeneration)`으로 바꾸며, final-address inline
  payload generation 2와 stable screen target의 결속, 제품 detach teardown의 payload exact-once 정산을 runtime 2개+boundary
  1개로 Debug·ReleaseFast exact-count한다. reducer Decision/executor 전수 parity와 reachable sequence는 e2b,
  close/mixed outcome·app-global budget·peak RSS는 e3 범위이므로 e2a만으로 CR2e 완료나 reconnect 제품 진입을 뜻하지 않는다.
- 영속 세션 호스트 CR2e-e2b product executor gate: `zig build test-session-host-cr2e-e2b`. CR2e-e2a를 상속하고
  제품 `RemoteRuntime`의 final-address executor와 inline `PreparedReconnect`, reducer state의 effect-success-last publication,
  actual candidate prepare/abort/publish/retiring reclaim, 31개 Decision의 closed generation-effect parity와 initial state에서 도달 가능한
  canonical sequence 전수를 runtime 4개+boundary 1개로 Debug·ReleaseFast exact-count한다. inline executor 증가는 runtime당
  256바이트, 4,096-runtime 상한에서 1 MiB이며 runtime size golden으로 고정한다. 현재 generation mutation이 없는 decision은
  `retain`으로만 분류한다. mutation seal·authority/retry/close effect의 실제 제품 결속, 외부 reconnect ingress,
  close 경쟁·mixed outcome·app-global count/byte budget·peak RSS는 e3 범위이므로 e2b만으로 CR2e 완료를 뜻하지 않는다.
  다음 e3는 e3a1 actual candidate/retiring allocator-ledger logical charge, e3a2 fixed inventory bound와 별도
  ReleaseFast RSS 측정 prerequisite, e3b 실제 동시 runtime 모델 기반 app-global cap/cap+1 및 budget lease 아래
  mutation·authority·retry·close actual effect, e3c sole external ingress와
  close 경쟁·mixed outcome 순서로 닫는다. e3a 측정 전 reconnect publish를 제품 entrypoint에서 열거나 임의 상한을
  정책으로 고정하지 않는다.
- 영속 세션 호스트 CR2e-e3a1 resident ledger gate: `zig build test-session-host-cr2e-e3a1`. CR2e-e2b를 상속하고
  empty-screen 제품 fixture에서 `RemoteGeneration` candidate prepare가 추가하는 structural base allocation 1개와
  CR6d typed event-payload allocator와 CR5b-2a retirement preparation owner를 반영한 generation별 exact 값은
  `src/platform/macos/session_host/remote_runtime.zig`의 `expected_generation_size`를 단일 출처로 사용하고,
  abort의 baseline 복원, publish 동안 current+retiring 동시 resident, reclaim 뒤 heap current 1개만 남는 두 연속
  reconnect, owner teardown final 0을 runtime 2개+boundary 1개로 exact-count한다. 이는 가변 screen/metadata를
  포함하지 않는 allocator logical base lower bound이며 raw process RSS나 app-global cap을 대신하지 않는다.
  실제 bounded workload의 별도 ReleaseFast child RSS와 structural tracked bound는 e3a2, 근거 기반 정책 cap은 e3b다.
- 영속 세션 호스트 CR2e-e3a2 resident budget/RSS gate: `zig build test-session-host-cr2e-e3a2`. CR2e-e3a1을
  상속한다. generation당 구조적 charge는 host의 `base_update_max_bytes`이고 fixed inventory는 reconnect mutation
  lease와 같은 64개다. 둘의 곱은 표현 가능한 tracked bound일 뿐 app-global 정책 예산이 아니며, 실제 정책은 e3b의
  동시 runtime 모델에서 결정한다. fixed entry
  budget 5개와 typed JSON validator 2개를 Debug·ReleaseFast로, actual 64 current→64 candidate+retiring workload
  1개와 별도 exec ReleaseFast child artifact 1개 + parent/watchdog artifact 2개를 ReleaseFast로, source boundary 1개를 Debug·ReleaseFast로
  exact-count한다. child는 parent-minted 128-bit run nonce, `LOCAL_PEERPID`, stream type을 검증하고 stdio/FD 198 외
  inherited descriptor를 닫는다. RSS artifact는 `tests/artifacts/perf/session-host-reconnect-rss-macos.json`이며 독립 validator가
  baseline/pressure 원시 표본 각 7개의 process identity와 중앙값, logical/RSS/footprint delta, 64 MiB allocator
  측정 tolerance, child exit 0과 actual final generation/bytes/allocation zero receipt를 다시 계산한다. 64 MiB는
  allocator overhead의 측정 근거나 e3b 정책 예산이 아니라 gross anomaly를 잡는 conservative harness tolerance다. e3b의
  budget lease 실제 stable-owner 결속과 e3c의 sole ingress·close/mixed outcome은 아직 포함하지 않으므로 이 gate만으로
  CR2e 또는 CR4 완료를 뜻하지 않는다.
- 영속 세션 호스트 CR2e-e3b1 reconnect admission budget gate: `zig build test-session-host-cr2e-e3b1`. CR2e-e3a2를
  상속하고 process-global queued admission cap 64, active resident entry cap 8, GUI reconnect 전용 128 MiB resident
  byte cap을 Debug·ReleaseFast에서 exact-count한다. 작은 charge는 active 8개까지 성공하고 아홉 번째는 mutation 0이며,
  `base_update_max_bytes` charge는 7개까지 성공하고 8번째는 byte cap 때문에 mutation 0이다. 이 gate는 typed budget 거부와
  정책 상한, final-address/PID/process-nonce/incarnation/domain lease와 fork/same-address replay 거부를 닫는다.
  sealed admission queue 보존·후속 drain 및 actual `ReconnectProductExecutor` 결속은 e3b2,
  외부 ingress와 close 경쟁은 e3c다. daemon의 128 MiB budget과는 숫자만 같고 owner/process 회계를 공유하지 않는다.
- 영속 세션 호스트 CR2e-e3b2 admission drain gate: `zig build test-session-host-cr2e-e3b2`. e3b1을 상속하고
  process-global sealed admission row가 8-entry/128 MiB resident budget에 막히면 같은 projection으로 admitted 상태를
  보존하고, lease release 뒤 actual `RemoteRuntime`의 final-address executor에 다시 결속되는지 Debug·ReleaseFast에서
  drain 1개+executor 1개+boundary 1개로 exact-count한다. executor는 candidate lease를 mutation seal·authority commit의
  retain 구간에 보존하고 actual generation publish 뒤 current로 바꾼 다음 retiring reclaim과 함께 final zero로 회수한다.
  외부 reconnect ingress와 close 경쟁·mixed outcome은 e3c 범위다.
- 영속 세션 호스트 CR6e-c3b2c host 단위 resident charge gate: `zig build test-session-host-reconnect-host-charge`. e3b 체인을
  상속하지 않는 독립 step이다(in-process socketpair fixture만 써서 실제 host를 띄우지 않는다). host admission 하나가 charge
  하나만 잡아 runtime 8개 이상인 host도 재접속을 시작하는지 N=7·8·13, 예산 대기, anchor 이탈, identity-only executor로
  정산 없는 teardown까지 Debug·ReleaseFast에서 8개를 exact-count하고 경계 1개를 함께 돈다. Debug는 PR의 `test-macos-only`에, 경계는 check-boundaries에 걸린다.
  같은 step 이 CR6e-c3b2d(재연결 강제 resize 의 viewport 출처·관문 버림 진단) 판정자 3개와 경계 1개를 필터로 함께 돌아 합계 12+2다.
- 영속 세션 호스트 무로그 종료 경계: `zig build test-session-host-silent-diagnostics`. 업그레이드 coordinator 의 모든
  `handoff_failed` 산출 줄이 4 줄 안에 단계 기록을 두는지(라벨 유일성·authority 전이 에러 이름 포함), host 자연 종료와
  listener 깨짐이 로그 한 줄을 남기고 나가는지, `createTerm` 이 죽은 spawn host 재시작 **전에** `runtime_death` 를 기록하지
  않는지를 주석을 걷은 문법 자리로 잰다. 실행 없이 소스만 읽고 check-boundaries 에 걸린다.
- 영속 세션 호스트 CR2e-e3c1 coordinator ingress gate: `zig build test-session-host-cr2e-e3c1`. e3b2를 상속하고
  final-address reconnect-only `SessionHostCoordinator`가 AppSession frame의 sole drain을 소유하는지 Debug·ReleaseFast로
  exact-count한다. queue/budget은 `AppProcessIncidentOwner`, runtime map은 `RemoteTermBackend`에 그대로 남고 coordinator는
  raw pointer를 저장하지 않으며 process identity·owner thread·backend singleton generation/seal을 매 turn 재검증한다.
  copied/stale/foreign-thread coordinator와 backend reinstallation ABA는 queue·budget·runtime mutation 0이다. typed external event와
  close/mixed outcome은 e3c2/e3c3, actual socket receipt는 CR4이므로 e3c1만으로 제품 reconnect 완료를 뜻하지 않는다.
- 영속 세션 호스트 CR2e-e3c2 typed external receipt gate: `zig build test-session-host-cr2e-e3c2`. e3c1을 상속하고
  Debug/ReleaseFast에서 coordinator receipt 1개와 boundary 1개를 실행한다. pointer-free evidence의 exact projection과
  direct-release receipt의 final address, process identity,
  backend singleton/runtime row/reducer projection, copy·replay·stale mutation 0을 검증한다. 실제 socket issuer와
  `connectExistingHost`는 CR4이므로 이 gate는 wire reconnect 완료 증거가 아니다.
- 영속 세션 호스트 CR2e-e3c3 typed close event gate: `zig build test-session-host-cr2e-e3c3`. e3c2를 상속하고
  Debug·ReleaseFast에서 close receipt 1개와 boundary 1개를 exact-count한다. coordinator가 pointer-free termination request,
  reconnect quiesced, timeout, abandon event를 current backend/runtime row에서 직접 projection하고 keyed one-shot receipt로
  봉인한다. preserve-old, paused notice, publish-new, retry freeze, terminal finish의 다섯 actual executor effect와 candidate/current
  lease 정산을 검증하며 invalid/copy/replay/stale-row/expired/deadline-before-timeout은 runtime·budget mutation 0이다. e3a2의
  별도 PID RSS/final-zero artifact를 상속하지만 actual socket close-event issuer와 `connectExistingHost`는 CR4 범위다.
- 영속 세션 호스트 CR3b R2a detach placeholder gate: `zig build test-session-host-cr3b-r2a`. CR2e-e3c3을 상속하고
  Debug·ReleaseFast에서 production `RemoteGeneration` R2a 행 2개, stable proxy reader exclusion 1개, Client raw-lifecycle
  fail-close 1개와 source boundary 1개를 exact-count한다. committed
  admission-close permit과 stable proxy writer gate를 결속해 `live -> unavailable`과 exact current Client의 detached tombstone을
  함께 게시하고, 실제 socket fd·poison 상태·connection generation을 보존한다. wrong generation preflight는 proxy·permit·Client
  mutation 0이다. 이 dormant leaf의 제품 caller는 0이다. final-address cleanup handle과 callback/fd close, 새 Client
  allocation/current 교체, retired Client destroy는 각각 R2b·R2c·R3 범위이며
  이 gate만으로 R2 또는 실제 reconnect 완료를 뜻하지 않는다.
- 영속 세션 호스트 CR3b R2b final cleanup handle gate: `zig build test-session-host-cr3b-r2b`. R2a를 상속하고
  Debug·ReleaseFast에서 production `RemoteGeneration` cleanup 행 3개, ClientSlot hostile 행 1개와 source boundary 1개를
  exact-count한다. admission close 뒤 caller-owned final-address handle이 실제 socket fd, nonzero pending frame와 allocator,
  external-mode deinit reservation을 봉인한다. stable proxy writer gate에서는 Client의 fd/pending owner만 handle로 이동하고,
  callback-bearing external cleanup과 close/free는 gate 밖에서 exact once 수행한다. copied handle, wrong generation과
  Client-owned allocation에 겹친 handle destination은 proxy·Client·permit·resource mutation 0이며 abort 뒤 admission을 다시 열 수 있다. 이 dormant leaf의 제품 caller는 0이고,
  새 Client allocation/current 교체와 retired Client destroy는 각각 R2c·R3 범위다. 따라서 이 gate만으로 R2 또는 실제
  reconnect 완료를 뜻하지 않는다.
- 영속 세션 호스트 CR3b R2c current publication gate: `zig build test-session-host-cr3b-r2c`. R2b를 상속하고
  Debug·ReleaseFast에서 final-address `PreparedClientReplacement`가 완성된 새 Client node와 checked-monotonic
  connection generation을 registry/current pointer에 함께 게시하는 성공 행과 copied-handle abort/old-registry 복구 행 2개,
  HostAdapter compatibility facade 행 1개, source boundary 1개를 exact-count한다.
  prepare는 usable한 live fd를 가진 replacement만 받아 no-fail publish의 전제를 미리 닫는다.
  게시 전 old registry admission은 닫히고 게시 뒤 old node는 detached retired inventory에 남으며 R3 전에는 destroy하지 않는다.
  managed incident binding은 새 final Client 주소와 generation으로 다시 봉인하고, 게시 뒤 첫 attachment reservation도 새
  current generation을 발급한다. prepared seal은 unpublished candidate 전체 backing digest를 결속해 publish/abort 전
  wire·codec·binding·owner graph 변조를 거부한다. 두 번째 행은 candidate codec drift와 max generation의 checked-add 실패도 mutation 0으로 고정한다.
  이 dormant leaf의 제품 caller는 0이고,
  R3 reclaim과 CR3c 실제 reconnect integration은 아직 완료 증거가 아니다.
- 영속 세션 호스트 CR3b R3 retired reclaim gate: `zig build test-session-host-cr3b-r3`. R2c를 상속하고
  Debug·ReleaseFast에서 exact 2-slot retired inventory의 generation 1→2→3 publication, cap 2 세 번째 prepare mutation-0 reject,
  pure Client readiness와 final-address `PreparedRetiredClientReclaim`, generation 1 첫 tick 뒤 generation 4 게시와 generation 2→3 tick destroy/final zero 행 1개,
  copied/stale/digest-readiness drift destroy-0 행 1개, HostAdapter tick-end facade 1개와 source boundary 1개를 exact-count한다.
  reclaim no-fail suffix만 Client graph·node registry·accounting과 allocator destroy를 소유한다. 이 R3 gate 자체는 제품 caller를
  실행하지 않으며 sole 제품 caller와 CR3c `RemoteGeneration` integration은 CR3c2 gate가, socket reconnect는 CR4가 소유한다.
- 영속 세션 호스트 CR3c C1 generation publication integration gate: `zig build test-session-host-cr3c-c1`. R3를 상속하고
  Debug·ReleaseFast에서 old attachment terminalization→admission close→R2a/R2b/R2c→forward-recovery candidate prepare를 실제 실행하고,
  R2c가 게시한 `PreparedClientReplacement` receipt와 production `RemoteGeneration` candidate가 같은 HostAdapter 및 exact
  old/next connection generation을 공유하고 R2a placeholder와 candidate shell generation이 같을 때 stable screen writer gate 안에서 screen target과 RemoteGeneration slot을
  게시하는 성공 행 1개, adapter/generation/copy drift가 screen/RemoteGeneration mutation 0이고 published Client graph를 보존하는 행 1개와 source boundary 1개를
  exact-count한다. 양쪽 generation 1 owner는 retiring으로 보존하고 destroy는 0이다. ordered retiring reclaim/final zero는 CR3c2,
  actual `connectExistingHost` socket issuer는 CR4이므로 이 gate만으로 CR3c 또는 실제 reconnect 완료를 뜻하지 않는다.
- 영속 세션 호스트 CR3c C2 ordered retiring reclaim gate: `zig build test-session-host-cr3c-c2`. C1을 상속하고
  Debug·ReleaseFast에서 retiring `RemoteGeneration`과 oldest retired Client의 exact connection generation을 final-address
  prepared authority로 함께 고정한다. process PID/nonce, owner·slot·node incarnation을 함께 검증하고 old generation attachment가
  이미 terminalized 된 경우만 no-fail suffix에 admit한다. 성공 행은 RemoteGeneration attachment·observation teardown 뒤 같은 tick-end turn에서
  Client node를 회수하고 양 inventory final zero를 검증한다. hostile 행은 generation mismatch, copied receipt, prepare 뒤
  RemoteGeneration drift를 첫 destroy 전에 거부하고 두 owner를 보존한다. 제품 source boundary 1개를 함께 exact-count한다.
  이 gate로 CR3c의 구조적 publication/reclaim integration은 닫히지만 actual `connectExistingHost` socket reconnect는 CR4다.
- 영속 세션 호스트 CR4a observer candidate prerequisite gate: `zig build test-session-host-cr4a`. CR3c2를 상속하고
  Debug·ReleaseFast에서 CR3c의 unavailable shell과 이미 게시된 fresh Client replacement를 같은 `HostAdapter`에 결속한 뒤,
  observer attach와 initial snapshot을 final-address RemoteGeneration candidate 안에서 실행한다. typed reject는 candidate와
  attachment 권위만 정산하고 게시된 Client를 usable로 보존한다. EOF는 동일 Client node·generation과 unavailable shell을
  보존하되 해당 Client transport를 fail-close하므로 다음 replacement 시도가 필요하다. 같은 gate의 screen/server prerequisite
  2개는 initial snapshot sequence 0, 이후 resync/fallback snapshot과 delta exact +1, output admission 전 rollback mutation 0과 commit 뒤 subscription frontier 전진을
  검증한다(최적화 모드당 observer candidate/catch-up 3 + frontier 2 + barrier contract 2 + catchup stage contract 2 + decoded-cell projection 1 + catchup byte-cap leaf 1 + host pending state 1 + host capability/subscription owner 1 + actual catchup response control-queue admission 1 + host frontier/screen+barrier queue admission 1 + client barrier demux 6 + poll-owner process-seal 1 + restore fresh-exec process-seal bootstrap 1 + MRSH kind/header 2 + bounded exact-host connect 1 + backend-owned connect job 6 + boundary 1). catchup stage contract는 일반 inbox와 별도로 batch 64개, encoded 16 MiB, decoded cell 1,048,576개 상한과 final-address receipt storage를 고정한다. host frontier 행은 `RuntimeManager`가 core-lock projection과 immutable frontier를 함께 발급하고, pending identity의 screen frame 뒤 fixed barrier를 같은 subscription batch 마지막에 실제 queue admission한 뒤에만 base/frontier와 admitted row를 함께 commit하며 copy/PID/process-nonce/Client-address/ConnectionKey/thread drift와 prepare rollback을 mutation 0으로 거부한다. client demux 행은 negotiated capability를 hello provenance에 고정하고, RPC/sibling screen 사이의 barrier를 기존 Client demux의 bounded inbox에 보존한 뒤 하나의 absolute deadline 아래 exact stream/identity만 소비한다. duplicate/cap+1/OOM과 buffered-expired deadline은 fail-close하고 socket flags는 성공과 복원 실패에서 exact 정산한다. actual socket candidate 행은 snapshot 0 뒤 delta 1과 exact barrier를 적용해 final-address staged receipt를 만들고, gap·malformed delta·batch/cell cap+1·missing barrier는 receipt 0과 새 Client fail-close로 닫는다. byte-cap leaf는 마지막 초과 batch를 화면 apply 전에 회수하며 accounting mutation 0을 검증한다. actual issuer 제품 행은 실제 daemon manifest/socket을 `connectExistingHostUntil`로 통과하고 fresh Client를 final-address `RemoteTermBackend` job 안에 exact once 보존한 뒤, 같은 adapter의 unavailable shell 전환과 Client replacement를 exact once 게시한다. 같은 job은 connect에서 발급한 absolute deadline을 observer attach·snapshot·catch-up barrier까지 재생성 없이 전달하고 final-address candidate와 staged receipt를 소유한다. replay·runtime/receipt/state drift는 mutation 0이며 deadline 만료는 candidate 전에 sealed failure와 새 Client fail-close로 닫고, staged receipt 만료 뒤에는 제품 consume 0이지만 canonical cleanup은 가능하다. backend 종료는 terminal RemoteGeneration 뒤 retired Client 순서로 정산한다. replacement node OOM은 forward-failed 상태로 봉인해 rollback·재시도를 금지한다. allocator fail-index 행은 connect/job, replacement node, observer/snapshot/delta/staged receipt의 첫 성공+1까지 순회하며 각 반복 뒤 retired Client·pin·cleanup/batch registry·barrier inbox와 allocator bytes final 0을 검증한다. local socket idle은 caught-up 증거가 아니다. 이 prerequisite는 status/takeover, RemoteGeneration publication, input/forced resize를
  완료하지 않으며 CR4b/CR4c가 각각 소유한다.
  중립 contract prerequisite로 시작한 host/client identity 분리와 fixed barrier DTO는 이제 host issuer가 소비한다.
  MRSH kind/header의 generic admission은 닫힌 채 host 전용 sealed batch만 subscription queue에 들어간다.
  실제 global queue-pressure 거부도 queued prefix·base/frontier/pending mutation 0으로 닫고, 화면 변화가 없는 제품 turn은 idle 성공 대신 barrier-only batch exact 1을 admit한다. projection/new-base/barrier/frame/list preparation의 allocation fail-index도 성공점까지 pending/frontier mutation 0으로 검증한다. candidate-local staged receipt는 actual backend issuer가 소유하며 CR4a 완료 증거에 포함된다.
  bounded issuer만 빠르게 재검증할 때는 `zig build test-session-host-cr4a-issuer`를 사용한다. Debug·ReleaseFast 각각 실제
  daemon/manifest/socket connect 1개와 backend job ownership/replacement/candidate/fail-index 6개를 exact-count한다. actual issuer는
  typed reject를 usable terminal job으로, deadline·transport·protocol failure를 exact first-poison reason의 fail-closed job으로 구분한다.
  `RemoteTermBackend` host job의 allocator fail-index는 host당 same-adapter replacement·staged receipt exact 1, 단일 absolute deadline,
  pre-publication graph mutation 0, post-publication Client fail-close와 candidate/receipt/ledger final zero를 첫 성공+1까지 검증한다.
  이 focused gate와 전체 CR4a/boundary gate가 green이면 CR4a를 완료로 세며 CR4b takeover와 CR4c publication은 여전히 미완료다.
- 영속 세션 호스트 CR4b controller takeover gate: `zig build test-session-host-cr4b`. CR4a를 상속하고 현재 제품
  slice는 Debug·ReleaseFast마다 mutation owner 1개, paused paste policy 2개, stable queue seal 2개, actual socket takeover 2개,
  actual backend job 3개와 boundary 1개를
  exact-count한다. CR4a placeholder publication은 mutation owner를 old generation에 남겨 새 input과 queue pump를 막으면서
  기존 queue를 보존한다. staged receipt 뒤 active lease drain을 기다린 다음 key/control/IME 원문은 secure-zero하고 metadata만,
  완전한 paste 하나만 runtime 1 MiB/app-global 8 MiB/10분 TTL owner로 이동한다. backend job은 canonical mutation digest를
  final-address seal에 넣고 `candidate_staged -> mutation_sealed`를 exact once 게시한다. 같은 absolute deadline 아래
  `controller.status`와 generation-CAS `controller.takeover`를 각각 최대 한 번 실행하며, 성공은 staged observer를
  local mutation 권위가 없는 quarantined `controller_evidenced` receipt로 바꾼다. conflict는 usable Client를 보존하고,
  response-loss/pre-takeover failure는 Client를 fail-close한 뒤 candidate를 정산한다. CR4c RemoteGeneration publication,
  cleanup-binding/controller role promotion, forced resize와 input은 아직 완료하지 않는다.
- 영속 세션 호스트 CR4c C1 controller-binding promotion gate: `zig build test-session-host-cr4c-c1`. CR4b를 상속하고
  Debug·ReleaseFast actual backend job에서 `controller_evidenced` observer의 cleanup registry RPC identity, transport binding,
  attachment-local role을 같은 controller generation으로 final-address 승격한다. success 뒤에도 stable shell은 unavailable이고
  mutation seal과 candidate ownership은 유지되며 public input은 Unauthorized, generation publication·forced resize·reclaim은 0이다.
  C2의 candidate 전용 forced-first-resize, CR3c stable screen+RemoteGeneration publication, 새 generation input과 ordered reclaim은
  이 C1 gate의 완료 증거가 아니다.
- 영속 세션 호스트 CR4c C2 publication gate: `zig build test-session-host-cr4c-c2`. C1을 상속하고 Debug·ReleaseFast마다
  actual manifest/socket backend 행 2개, publication proof-loss subprocess 1개, actual socket forced-resize matrix 1개,
  mutation reopen 행 1개와 source boundary 1개를
  exact-count한다. success는 현재 local
  viewport forced resize 뒤 RemoteGeneration+stable screen을 게시하고 reconnect executor와 mutation owner를 같은 새 shell
  generation으로 전진시킨 다음 controller evidence, retiring RemoteGeneration, retired Client 순서로 정산하며 public input을
  새 generation에서 실제 전송한다. expired resize는 candidate/controller stage를 소비하고 새 Client를 fail-close하되 이미
  봉인된 mutation digest와 unavailable shell을 보존한다. umbrella `zig build test-session-host-cr4c`는 이 gate를 상속한다.
  actual socket matrix는 success/stale/wrong-size/EOF/OOM과 exact poison provenance를 구분한다. publication suffix의
  controller-generation drift는 실제 host job subprocess에서 common proof-loss exit 86으로 끝나고, 자식 process group과
  manifest/socket artifact를 부모가 유계 정산한다. 이 gate가 green이어도 실제 AppKit 수동 사용과 다중 runtime/Window는
  각각 CR6/CR5 전까지 완료로 세지 않는다.
- 영속 세션 호스트 CR5a multi-runtime ledger contract gate: `zig build test-session-host-cr5a`. CR4c를 상속하고
  Debug·ReleaseFast마다 pointer-free runtime-set contract 4개와 source boundary 1개를 exact-count한다. 같은 host job의
  canonical row는 runtime handle 순으로 정렬되고 handle/runtime address/runtime ID 중복, 4,096 cap+1, zero identity, raw enum 손상과 illegal
  ledger/local/mutation 조합을 mutation 전에 거부한다. set과 summary는
  `{job_generation,host_id,pool_membership_generation,expected_connection_generation}`을 함께 결속한다. terminal summary는 `published_old=0`과
  `published_new + frozen_unavailable + ended = total`, `retry_reserved = frozen_unavailable`을 checked arithmetic으로 증명하며,
  입력은 `new_controller_evidenced + published_new + open`의 conjunction에서만 열린다. 이 gate는 CR5 host job이 소비할
  값 계약을 먼저 고정하는 prerequisite이며 제품 caller는 0이다. 실제 `HostReconnectJob` runtime-set owner, 2 Window·다중
  runtime publication, k번째 실패 forward resolution과 Window move/close 경쟁은 후속 CR5 제품 gate 전까지 완료로 세지 않는다.
- 영속 세션 호스트 CR5b-1 runtime-set product owner gate: `zig build test-session-host-cr5b1`. CR5a를 상속하고
  Debug·ReleaseFast에서 backend-owned final-address runtime-set 제품 행 2개와 source boundary 1개를 exact-count한다. actual connect가
  시작되기 전에 같은 host의 runtime만 handle 순으로 봉인하고 sibling host를 제외하며, empty/OOM/copy/replay와 runtime
  membership·address·generation·runtime-id drift는 Client publication 전 mutation 0으로 거부해야 한다. 이 gate의 green은
  runtime-set capture 제품 배선을 뜻하지만 runtime별 observer/takeover/publication, k번째 실패 forward resolution,
  Window move/close 경쟁이나 CR5 완료를 뜻하지 않는다.
- 영속 세션 호스트 CR5b-2a host-wide prepublication preparation gate: `zig build test-session-host-cr5b2a`. CR5b-1을
  상속하고 Debug·ReleaseFast에서 3-runtime 제품 행 1개와 source boundary 1개를 exact-count한다. attachment/stable-screen
  prepared authority를 전부 먼저 봉인하고, k번째
  Busy·corrupt·identity drift는 앞선 prepared row만 취소하고 runtime·screen·shared Client·ledger mutation 0이어야 한다.
  이 gate는 shared Client retirement/replacement, observer candidate, takeover/publication을 실행하지 않는다.
- 영속 세션 호스트 CR5b-2b shared replacement gate: `zig build test-session-host-cr5b2b`. 2a를 상속하고 모든 runtime의
  unavailable no-fail suffix 뒤에만 shared old Client cleanup과 same-adapter replacement를 각각 exact 1 수행한다. runtime별
  Client replacement 반복과 sibling attachment가 남은 상태의 Client deinit은 0이다. replacement node allocation·identity 발급은
  suffix 전 final-address reserved preparation에서 끝내고, 준비 실패는 fresh/old Client와 전 runtime mutation 0, commit suffix의
  allocation/callback 0을 검증한다. Debug·ReleaseFast 각각 reserved-node/OOM·abort 제품형 행 1개,
  three-runtime shared-publication 제품 행 1개, source boundary 1개를 exact-count한다.
- 영속 세션 호스트 CR5b-2c runtime transaction gate: `zig build test-session-host-cr5b2c`. 2b를 상속하고 동일 published
  replacement receipt에서 각 runtime의 CR4 observer/takeover/publication을 전진시킨다. 3-runtime success와 k번째
  `authority_conflict`에서
  rollback 0, finite forward resolution, `published_old=0` terminal summary와 final resource zero를 확인한다. 각 최적화
  모드에서 allocation-free cursor 계약 3개, 실제 manifest/daemon/socket을 지나는 three-runtime success 및 k=1/2/3
  usable-connection conflict
  제품 행 2개, source boundary 1개를 exact-count한다. success는 각 runtime의 retiring generation만 먼저 정산하고 마지막
  terminal summary에서 shared retired Client를 exact once 회수한다. failure는 앞선 published generation을 보존하고 retry가
  필요한 frozen suffix가 참조하는 shared retired Client/receipt를 terminal job에 유지했다가 backend 정산에서 remote-first로
  회수한다. 첫 success 뒤 shared Client terminal failure는 앞선 행을 `published_new/open`으로 잘못 봉인하지 않고 terminal
  summary 게시 0으로 거부한다. 그 all-row 전이는 바로 다음 CR5c gate가 소유한다.
- 영속 세션 호스트 CR5c host-wide terminal failure gate: `zig build test-session-host-cr5c`. CR5b-2c를 상속하고 첫 runtime
  publication 뒤 shared Client가 terminal이 된 실제 manifest/daemon/socket 행에서 이미 게시된 generation까지 전부
  `frozen_unavailable/closed`로 전환한다. 게시됐던 행은 `new_controller_evidenced` provenance를 유지하고 untouched suffix는
  `old_valid`로 남기되 input은 전 행에서 닫힌다. 전 published row의 retirement를 먼저 준비한 뒤 allocation/callback 없는
  no-fail unavailable suffix와 `published_new=0`, `retry_reserved=total` terminal summary를 검증한다. 두 번째 runtime
  lookup을 의도적으로 실패시킨 preflight 행은 첫 번째 prepared owner를 abort하고 job/row를 mutation 0으로 보존한 뒤 clean retry가
  성공함을 고정한다. retry에 필요한 terminal
  runtime/retired Client/replacement receipt는 job에 계속 결속하고 backend teardown에서 runtime-first로 정산한다. Debug·ReleaseFast마다 cursor 계약 1개, actual socket
  제품 행 1개, source boundary 1개를 exact-count한다. 2 Window move/close와 Take Control action 경쟁은 다음 CR5 Window gate다.
- 영속 세션 호스트 CR5d-1 Window transaction prerequisite gate: `zig build test-session-host-cr5d1`. CR5c를 상속하고
  Debug·ReleaseFast에서 terminal summary와 두 Window binding을 final-address owner/transaction으로 봉인하는 계약 3개와 source
  boundary 1개를 exact-count한다. canonical success는 handle 정렬·두 Window·full binding identity와 at-1 action admit을,
  hostile 표는 copy/move/replay, active/spent double-click, exact/+1 expiry-spent, Window/app-session/graph/runtime/surface/action generation 및
  terminal summary drift의 mutation 0을 검증한다. 제품 caller는 0이며 실제 AppSession topology, takeover/terminate wire,
  `termination_unconfirmed→abandoned_to_inventory`는 CR5d-2 전까지 완료로 세지 않는다.
- 영속 세션 호스트 CR5d-2 AppSession Window wiring gate: `zig build test-session-host-cr5d2`. CR5d-1을 상속하고
  backend terminal job의 canonical runtime row와 실제 두 AppSession Term binding으로 transaction을 준비한다. 기존
  `moveWorkspaceToSession` 뒤 stale action은 양 Window topology·close reducer·takeover/terminate wire mutation 0으로
  거부하고, close success는 typed `abandon_to_inventory` projection과 transaction을 함께 preflight한 뒤 one-shot consume,
  `termination_unconfirmed→abandoned_to_inventory`, terminate 없는 local detach/topology 제거 순서로 실행한다.
  Debug·ReleaseFast마다 actual AppSession 제품 행과 source boundary를 exact-count하며 double-click/replay, exact/+1 expiry,
  sibling Window/runtime와 같은 Window의 다른 host Term 보존을 포함한다. 이 gate는 CR5 Window 경쟁을 닫지만 real
  AppKit/IME/clipboard/soak CR6 완료는 아니다.
- 영속 세션 호스트 CR6a-1 Recovered Sessions derived projection gate: `zig build test-session-host-cr6a1`. CR5d-2를
  상속하고 Debug·ReleaseFast에서 app-global inert projection owner 4행(다중 live host 앞의 unreferenced dead-entry residue 포함), AppSession 제품 seam 1행과 source boundary 1행을 실행한다. 전체 Workspace
  binding+complete inventory reconcile, typed system rows, primary/opt-out/quick gating, transactional refresh를 검증하며
  launch collector/sidebar/adopt 제품 완료는 주장하지 않는다.
- 영속 세션 호스트 CR6a-2 launch collector/primary sidebar gate: `zig build test-session-host-cr6a2`. CR6a-1을
  상속하고 Debug·ReleaseFast에서 launch-before-terminal coordinator와 primary-only typed `Recovered Sessions` header/row
  3행(실 daemon/manifest/inventory 제품 경로와 dead/malformed host 보존 포함), ABI null/pointer 경계 1행,
  Swift source order 및 source boundary를 실행한다. secure discovery→canonical HostPool generation snapshot→별도
  ephemeral inventory→transactional projection→sidebar→restore/default-surface 순서와 secondary/quick 중복 0,
  rename/drag/drop/close/adopt/spawn/terminate/checkpoint 0을 고정한다. 이 gate는 row 표시까지이며 실제 click/Enter
  adopt와 fresh authority revalidation은 CR6b 전까지 완료로 세지 않는다.
- 영속 세션 호스트 CR6b explicit one-item adopt gate: `zig build test-session-host-cr6b`. CR6a-2를 상속하며
  Debug·ReleaseFast에서 projection generation·Workspace generation·HostPool adapter generation을 먼저 대조하고,
  fresh `host.info`의 host/upgrade/authority/lifecycle과 fresh `runtime.get`의 exact runtime identity를 검증하는 닫힌
  preflight 3행 및 source boundary를 실행한다. 제품 행은 실제 row click·검색 Enter, 하나의 5초 absolute deadline,
  orphan 새 비고정 탭·primary 검색 action에서 다른 실제 Window의 ended tombstone global manifest ordinal 제자리 교체와
  deferred surface 활성화를 검증한다. stale projection,
  stale manifest slot, fresh missing runtime, attach construction OOM과 peer-alive host stall은 topology/projection mutation 0과
  localized notice를 확인하고, OOM은 기존 host runtime 생존을 재조회하며 stall은 5초 deadline을 phase별로 재생성하지 않고
  bounded 종료한다.
  실제 daemon/manifest/HostPool을 쓰는 success·stale/missing 제품 행만 빠르게 재실행하려면
  `zig build test-session-host-cr6b-product`를 사용한다.
- CR0b runtime 수명 7개는 clean joined/detached와 writer failure 뒤 degraded joined 결과를 구분한다. stopping 이후 clock 실패와 실제 completion poll 오류는 backing을 해제하지 않는 degraded detached로 수렴하며 future AppHost ABI가 오류 provenance를 잃지 않게 한다.
- CR0b daemon bootstrap prerequisite 1개는 실제 `runSessionHost`와 같은 `bootstrapIncidentRuntime` 제품 leaf로 daemon PID·process/service nonce·runtime/service generation·초기 sequence 0과 unpublished joined 정산을 검증한다. 별도 pointer-free fixed-64 bootstrap transcript 계약 1개가 closed GUI/daemon role, zero reserved와 두 child 비교의 scalar 경계를 고정한다. bootstrap 4는 서로 다른 canonical artifact인 전용 GUI child(actual 4: named 1+root/import sentinel 3)와 daemon child(actual 1)를 fresh exec하고, expected role·각 64-byte transcript·EOF·exit 0을 2초 absolute watchdog으로 회수해 서로 다른 PID/process nonce/service nonce/app-instance nonce와 양쪽 sequence 0을 검증한다.
- 영속 세션 호스트 2c3d C3-3b2a process-seal prerequisite 집중 gate: `zig build test-session-host-2c3d-c3-3b2a` (neutral process-identity PID SSOT와 process-seal lifecycle, ready-last bootstrap, capability key source cutover, entropy/zero/terminal publication, Linux 실제 PID/fork 거부와 source boundary를 Debug·ReleaseFast로 실행하고 C3-3b1까지의 capability/reader/fork 회귀를 상속한다.)
- 영속 세션 호스트 2c3d C3-3b2b0 exact observation 집중 gate: `zig build test-session-host-2c3d-c3-3b2b0`. b2a gate를 상속하고 `RuntimeObservation.replace`의 0/1/near-cap exact capacity, canonical empty, progress 보존, allocation fail-index 원자성과 source boundary를 Debug·ReleaseFast로 실행한다. session-host event lifecycle과 제품 caller는 변경하지 않는다.
- 영속 세션 호스트 2c3d C3-3b2b1 trusted preparation seal 집중 gate: `zig build test-session-host-2c3d-c3-3b2b1`. b2b0을 상속하고 기존 trusted mirror의 take-time capability·canonical binding digest, package-internal instantaneous projection, named cleanup graph와 stateless typed transcript/progress MAC을 Debug·ReleaseFast 및 source-boundary로 검증한다. neutral 9개·service 8개·projection 1개·boundary 1개를 각 최적화 모드에서 exact-count로 실행한다. public EventView delta, correlation value/raw accessor, generic MAC·permit registry, allocation, `RemoteRuntime` field와 normal product caller는 모두 0이다.
- 영속 세션 호스트 2c3d C3-3b2b2 pure preparation recipe gate: `zig build test-session-host-2c3d-c3-3b2b2`. b2b1을 상속하고 pointer/slice/allocator/owned storage 0인 `EventPreparationRecipe`, allocation-free metadata recipe/size/fill, 기존 classifier 호환 adapter와 실제 `RemoteRuntime` 오류 출처 mapping을 Debug·ReleaseFast exact 17개로 검증한다. staged product caller와 `RemoteRuntime` field는 0이다.
- 영속 세션 호스트 2c3d C3-3b2b3 immutable owner preparation gate: `zig build test-session-host-2c3d-c3-3b2b3`. b2b2를 상속하고 final-address pending owner, canonical metadata real-take의 OOM 0..4+최초 성공 5, 세 preflight 거부, 4-part/3-part budget, reverse cleanup과 proof-loss/abort/actual-callback subprocess를 Debug·ReleaseFast로 검증한다. 최적화 모드당 unique 39개와 canonical adapter fresh replay 1개, 즉 actual 40회를 실행한다. 전체 `test-session-host`와 기본 `zig build test`의 core/exe aggregate는 이미 process seal을 초기화한 process에서 이 callback probe를 중복 실행하지 않고, 같은 exact test 하나만 compile한 fresh filtered artifact가 child의 fail-stop exit 86을 검증한다. probe 선택은 mutable environment marker가 아니라 compile-time test count와 runner의 `--maru-expect-tests=1` 검사를 함께 사용한다. umbrella `zig build test-session-host-2c3d-c3-3b2b`는 b2b0~b2b3 전체를 상속한다. normal product pump caller 0과 b4 전 product activation 미증명은 그대로 유지한다.
- 영속 세션 호스트 2c3d C3-3b3 atomic settlement gate: `zig build test-session-host-2c3d-c3-3b3`. b2b umbrella를 상속하고 final-address settlement lease `prepared -> admitted`, original owner+lease 없는 binding 단독 권위 0, Pending owner `prepared -> settling`과 sealed disposition, exact pending receipt 기반 registry release, closed ClientSlot action/evidence, same-owner Busy 3회 mutation 0 뒤 같은 attempt 성공, callback/fork/ABA/proof-loss를 Debug·ReleaseFast와 source-boundary로 검증한다. 최적화 모드당 unique component 36개와 product-prepared coordinator fresh replay 1회, fresh subprocess 5개, boundary 1개를 exact-count한다. subprocess의 pre-admission 행은 닫힌 argv 부정 matrix exact 11개와 canonical fd 198 non-FIFO 행도 같은 child artifact에서 실행하며 Client effect POST callback drift도 common proof-loss leaf로 수렴시킨다. watchdog 행은 marker 전 무응답, prefix를 쓴 채 열린 pipe hang, marker pipe EOF 뒤 child 생존, 정확히 16-byte를 쓴 뒤 정상 EOF, 16-byte cap 뒤 trailing marker, signal 종료를 실제 child와 typed observation으로 구분한다. deadline 행은 exact `SIGKILL` wait status까지 확인한다. b3 allocation callsite와 normal product pump, semantic publication/cleanup은 b4 전까지 0이다.
- 영속 세션 호스트 2c3d C3-3b5 common close progress gate: `zig build test-session-host-2c3d-c3-3b5`. b3 gate를 상속하고 기존 VTable 메서드 수를 유지한 `CloseProgress`·`RemoveProgress`, dormant Pending lifecycle readiness, final-address `RemoteRuntime.CloseAuthority`, backend-global 4,096 runtime cap, pointer-free 256 KiB 이하 scan scratch, frozen-max/cursor 기반 tick당 최대 16개 fair sweep, stale receipt relookup과 `CloseOperationPin`, final-address window close graph, in-process/AppSession 동기 close parity를 Debug·ReleaseFast와 source-boundary로 검증한다. inventory는 최적화 모드당 neutral contract 6개, lifecycle readiness 6개, close authority 8개, close sweep 8개, remote backend 8개, close graph 2개, AppSession parity 4개인 unique component 42개와 boundary 1개를 exact-count한다. b4가 실제 `event_pending` pump를 활성화하기 전이므로 generation pending close 제품 E2E와 semantic commit은 이 gate에서 완료로 주장하지 않는다.
- 영속 세션 호스트 2c3d C3-3b4 product semantic commit/pump gate: `zig build test-session-host-2c3d-c3-3b4`. b5 gate를 상속하고 중립 pump 계약 6개, Pending semantic commit 9개, 실제 Runtime event kind 9개, pump·round-robin 8개, async close parity 4개인 unique component 36개와 fresh proof-loss subprocess 3개, boundary 1개를 Debug·ReleaseFast로 exact-count한다. 실제 generation pump만 prepare→settle→semantic commit을 호출하며 Busy는 error나 ended가 아니라 다음 tick의 `event_pending`으로 보존한다.
- 영속 세션 호스트 2c3d C3-3b6 app-quit/current+이전 wire 회귀 shutdown gate: `zig build test-session-host-2c3d-c3-3b6`. b4 gate를 상속하고 중립 계약 8개, attempt/outcome 권위 10개, 종료 manifest snapshot 2개, app-quit transaction owner 2개, current admin connector 3개, current-host admin 9개, 이전 wire profile 7개, 진단 sink/bridge 8개, AppSession app-quit 5개인 unique component 54개와 actual-socket product replay 4개, fresh proof-loss subprocess 3개, boundary 1개를 Debug·ReleaseFast로 exact-count한다. target당 terminate 3회와 전역 15초 deadline, current barrier/inventory, 이전 wire ambiguous at-most-once, redacted fixed-64 진단, fd-only terminalization→owner zero→graph-last destroy와 host EOF 재접속을 실제 제품 경로로 검증한다. 보존한 universal ad-hoc 바이너리는 배포 호환성이나 공개 릴리스 증거가 아니라 C3-3b5 base+patch의 회귀 오라클이며, 실제 실행 전에 artifact와 patch SHA-256을 모두 확인한다.
  - frozen N-1 binary는 격리 override 도입 전 산출물이라 기본 실행에서는 실제 프로세스 행을 skip한다. 로그인한 GUI 사용자의 UID와 다른 전용 OS 계정인 일회용 runner에서만 `MARU_SESSION_HOST_EMPTY_SHARED_FIXTURE=ephemeral-runner-v1`을 명시한다. 로그인 사용자의 UID에서는 marker가 있어도 `SharedUserNamespace`로 실행 전에 실패하고, 전용 계정에서도 `/tmp/maru-<uid>`가 이미 존재하면 실패하며 기존 내용을 읽거나 정리하지 않는다. current 제품 자식 fixture는 이 예외를 쓰지 않고 launcher가 받은 격리 root를 반드시 상속한다. 공용 test runner는 상속된 `MARU_SESSION_HOST_ROOT`를 신뢰하지 않고 PID별 root로 항상 덮어쓰며, 테스트 자식 앱의 workspace checkpoint도 실제 사용자 저장소로 새지 않도록 `CFFIXED_USER_HOME`을 같은 PID별 격리 home으로 덮어쓴다. `HOME`이 실제 사용자 홈이거나 **쓸 수 없는 홈**(빈 값·`/` — 루트는 실제 캐시 XDG까지 「홈 아래」로 읽어 샜다)이면 실행마다 `mkdtemp`로 새로 만든 임시 홈 `/tmp/maru-home-<pid>-XXXXXX`(0700)로 바꾸고, 네 `XDG_*`(cache·config·data·state)를 모두 그 아래로 쓴 뒤 **그 환경으로 자기 자신을 다시 exec 한다** — 테스트가 띄운 제품 자식(`maru __session-host` 등)이 실제 `~/.cache/maru`에 쓰고 정리하던 것을 막는다. exec 인 이유: 시작 뒤 `setenv`만 하면 std가 붙잡은 envp 조각(`testing.environ` 등)은 실제 홈을 계속 봐서, 한 프로세스 안에서 두 홈이 갈려 app-host-abi 판정자 12개가 결정적으로 빨갰다(2026-10-04 실측). exec는 pid를 유지하므로 PID root와 정리 규칙이 그대로다. 이미 격리된 `HOME`은 그대로 두되, 비었거나 그 밖을 가리키는 `XDG_*`는 그 `HOME` 아래로 채우거나 옮겨 같은 식으로 다시 exec 한다 — fixture home을 받은 스텝이 셸의 실제 `XDG_CACHE_HOME`을 물려받던 틈이다. 그래서 macOS에서 `HOME`이 있는 테스트 실행(`zig build`로 띄우는 실행은 모두 그렇다)에서는 네 `XDG_*`가 **늘 설정돼 있다**. `HOME`이 **아예 없는** 실행(명시 환경으로 자기 자신을 다시 띄우는 fixture 자식 — 「HOME 없음」을 일부러 시험한다)은 건드리지 않는다. ⚠️ 그런 실행이 실제 캐시를 가리키는 `XDG_CACHE_HOME`을 물려받으면 제품의 캐시 유도 일부(`app_host_abi.controlBaseDir`는 XDG를 먼저 본다)가 그 캐시에 쓸 수 있다 — `env -u HOME`으로 직접 띄울 때만 닿는다. exec 전에 「고친 환경이면 다시 exec 할 일이 없다」를 확인해, 판정과 고침이 어긋나면 끝없는 self-exec 대신 사유를 찍고 실패한다 — `HOME=/` 에서 실제로 무한 루프가 났다(2026-10-07, 판정 함수는 `tools/test_runner_home.zig`와 그 판정자). 사용자 DB를 못 읽어 임시 홈도 「실제 홈」으로 보이는 경우는 사유를 따로 찍는다. 임시 홈을 `mkdtemp`로 만드는 이유: 예전 `/tmp/maru-home-<pid>`는 `EEXIST`를 받아들여 pid 재사용 때 이전 실행의 캐시를 물려받았고, 다른 사용자가 미리 둔 디렉터리·심볼릭 링크도 그대로 홈으로 썼다(2026-10-07). ⚠️ login(1)로 감싼 셸은 이 격리 밖이다(2026-10-06 재현): macOS PTY의 login 래퍼(`/usr/bin/login -flp <user> /bin/bash … exec -l <shell>`)는 `-p`로 나머지 환경(`XDG_*` 포함)은 지키지만 `HOME`·`USER`·`LOGNAME`·`SHELL`은 사용자 DB 값으로 다시 정한다(2026-10-07 실측). 그래서 `login = true`로 PTY를 띄우는 판정자(`pty/macos.zig`의 login wrapper 판정자들)와 앱 스모크의 대화형 셸은 실제 홈의 시작 파일을 읽고 로그인 기록을 갱신하며, 대화형 셸은 사용자 설정에 따라 history 같은 `HOME` 기준 파일을 실제 홈에 쓸 수 있다. 러너가 네 `XDG_*`를 늘 격리 홈 아래로 채워 두므로 XDG를 따르는 쓰기는 그 셸 안에서도 격리 홈에 남는다. 제품 자식과 `controlled_smoke`(`/bin/sh -c`, login 아님)는 격리가 그대로 먹는다 — 이 격리를 믿고 login 셸 판정자가 실제 홈에 쓰는 일을 만들지 않는다. (`tools/simple_test_runner.zig`의 `isolateSessionHostRoot`가 단일 출처)
  - **실제 `.app`/제품 실행파일을 띄우는 스모크도 같은 규율을 따른다.** `HOME`이나 `CFFIXED_USER_HOME`만 임시 위치로 바꾸는 것은 workspace만 격리할 뿐이다. non-test 제품 자식은 그대로 `/tmp/maru-<uid>`를 선택하므로 실제 앱의 manifest·owner lock·socket을 열거나 정리할 수 있다. 따라서 모든 제품 자식 fixture는 실행 전에 `HOME`·`CFFIXED_USER_HOME`을 fixture home으로 묶고 `MARU_SESSION_HOST_ROOT`를 그 fixture만 소유하는 짧은 `/tmp` 절대 root로 묶는다. 저장소 아래의 긴 home을 socket root로 재사용하면 macOS `sun_path` 상한을 넘을 수 있으므로 두 경로는 같을 필요가 없고, **둘 다 실제 사용자 경로와 분리돼야 한다.** 한 하네스가 둘 이상의 독립 앱 fixture를 띄우면 각 자식의 세 값을 함께 다시 지정한다. **`HOME`보다 먼저 읽히는 변수는 물려주지 않는다** — 에이전트 훅 자리(`CLAUDE_CONFIG_DIR`·`CODEX_HOME`)·XDG 넷·`MARU_CONFIG`·`MARU_PANE_ID`를 물려받은 시험 앱은 격리 home과 무관하게 부른 셸의 그 자리(사용자의 훅 파일·캐시·설정)에 쓴다(2026-12-11 미끼 실측 — 미끼 폴더에 `claude/settings.json`·`codex/hooks.json`이 생겼다). 기준 목록은 `build.zig`의 `home_overriding_env`이고 `isolateMacosProductTestAtRoot`가 그것을 단계 환경에서 지운다(물려받은 값일 때만 — 단계가 준 격리 값은 남긴다). 앱을 띄우는 셸 대본은 머리의 `unset` 줄, Python 하네스는 `HOME_OVERRIDING_ENV`로 자식 env에서 같은 이름을 뺀다 — 언어가 달라 사본이고, `tests/session_host_test_namespace_isolation_boundary.zig`가 사본마다 여덟 이름이 다 있는지 본다. 격리 값이 필요한 이름(`MARU_CONFIG` 등)은 그 뒤에 따로 준다. 수동 `macos-app` 실행은 테스트가 아니므로 이 규칙의 대상이 아니다.
- 영속 세션 호스트 2c3d C3-3c product socket/source-zero gate: `zig build test-session-host-2c3d-c3-3c`. b6 gate를 상속하고 열린 peer의 revoked·unknown·semantic failure actual socket component 3개, 봉인된 unknown의 ended 빠른 판별 회귀 1개, repo-wide raw `Client` event/effect source boundary 1개를 Debug·ReleaseFast로 exact-count한다. 세 제품 행은 wire read→generation take→prepare→settle→semantic commit을 통과하며 Pending/EventOwner/correlation/mirror/event queue가 source-zero이고 blocker/pin/quarantine이 event 전 live attachment 기준선으로 복귀하며 payload callback이 exact 1회인지 검증한다.
- 영속 세션 호스트 2c3e C1 scoped decoder gate: `zig build test-session-host-2c3e-c1`. Debug·ReleaseFast마다 neutral contract 4개, scoped owner 8개, actual-socket replay 3개, fresh proof-loss subprocess 3개, boundary 1개를 exact-count한다. typed request의 accepted inline response만 lexical decoder callback에 exact 1회 빌리고, callback 복귀 뒤 response source-zero와 reusable rearm 또는 protocol-failure terminal을 완료한다. C1의 제품 caller는 0이며 bound RPC family 전환은 C2, immediate EOF·unread RX-first parity는 C3가 소유한다.
- 영속 세션 호스트 2c3e C2 bound RPC family gate: `zig build test-session-host-2c3e-c2`. C1 gate를 상속하고 Debug·ReleaseFast마다 실제 `RemoteRuntime` 제품 RPC family 12개와 boundary 1개를 exact-count한다. resize, observation, selected text, link at, clipboard write, find, select op, core command, mouse report, notification, terminate, detach가 각각 typed `RuntimeRequest`와 C1 decoder owner를 통과하며, generation arm의 raw `callOrdered`·`Client.call` 직접 호출은 0이다. C1 bridge의 제품 caller는 attachment-owned seam 하나로 고정한다. immediate EOF·unread RX-first 및 legacy/generation cadence parity는 C3가 소유한다.
- 영속 세션 호스트 2c3e C3 socket cadence gate: `zig build test-session-host-2c3e-c3`. C2 gate를 상속하고 Debug·ReleaseFast마다 legacy/generation 공통 actual-socket cadence 12개와 source boundary 1개를 exact-count한다. immediate EOF와 완성 response+EOF, partial header/payload+EOF, response 전후 revoke/metadata/snapshot, malformed/unknown-correlation, unread revoke와 queued TX의 RX-first가 모두 제품 fixture로 green이며 boundary가 RX→settlement→TX와 decoder owner를 고정한다.
- 영속 세션 호스트 2c4 RuntimeConnection gate: `zig build test-session-host-2c4`. 2c3e C3를 상속하고 Debug·ReleaseFast에서 two-arm mode SSOT와 legacy/generation 제품 parity component, semantic facade exact 15 및 source boundary 1개를 검증한다. `RemoteRuntime.client`/nullable adapter 병렬 필드와 generation raw Client fallback은 0이어야 한다.
- 영속 세션 호스트 2d1 generation release gate: `zig build test-session-host-2d1`. 2c4를 상속하고 Debug·ReleaseFast에서 registry 결과·permit 4개, ClientSlot completed/retryable/strict-token 3개, 실제 GenerationAttachment retry→teardown 1개와 boundary 1개를 검증한다. unique component는 최적화 모드당 exact 8개이며 첫 retryable 동안 target free와 신규 sibling read/release는 0, teardown fresh permit 뒤 target free는 exact 1이어야 한다.
- 영속 세션 호스트 2d2 terminal handoff gate: `zig build test-session-host-2d2`. 2d1을 상속하고 Debug·ReleaseFast에서 neutral handoff 3개, registry aggregate 4개, RemoteAttachment trigger/tombstone 3개, ClientSlot typed teardown 3개, 실제 GenerationAttachment terminal handoff 1개와 boundary 1개를 검증한다. unique component는 최적화 모드당 exact 14개다.
- 영속 세션 호스트 2d3 callback/proof-loss gate: `zig build test-session-host-2d3`. 2d2를 상속하고 Debug·ReleaseFast에서 unique component 12개, stage별 전용 fresh-exec subprocess 3개, boundary 1개를 실행한다. pre-callback proof loss는 free 0, post-callback proof loss는 target free exact 1 뒤 공통 `fatalIntegrity(.proof_loss)` exit 86, callback reentry는 같은 Client mutation `Busy`와 독립 Client read 허용을 exact transcript로 검증한다.
- 영속 세션 호스트 CR3a-2e actual attach parity gate: `zig build test-session-host-2e`. 2d3을 상속하고 generation attach의 binding·cleanup row·pin·batch adapter가 wire 전에 준비되는지, accepted stream이 allocation 없는 suffix로 exact once 결속되는지 검증한다. 최종 gate는 Debug·ReleaseFast마다 준비 계약 4개, actual socket 6개, rollback 4개, boundary 1개를 exact-count한다.

### 원격 SCM 화면을 찍는다 (제품 Metal 경로)

원격 히스토리는 **실물 sshd · control socket · 원격 저장소가 동시에** 있어야 화면이 선다. 그래서
그 축은 오래도록 「손으로 봐야 하는 것」으로 남아 있었고, [PR 체크리스트](pr-checklist.md)가 요구하는
PNG 캡처 없이 PR 이 올라갔다. 설비는 이미 있었고(원격 하니스 · 강제 픽스처 · `MARU_SCREENSHOT`)
잇는 자리만 없었다.

```sh
zig build macos-app-bundle                                   # 앱이 먼저 있어야 한다
sh tools/remote-scm/capture.sh /tmp/rs7.png                  # 히스토리 목록
sh tools/remote-scm/capture.sh /tmp/rs7-x.png MARU_FORCE_SCM_COMMIT_EXPAND=0   # 커밋을 펼친 화면
```

⚠️ **이 스크립트는 빌드를 안 한다.** 코드를 고치고 곧바로 부르면 **옛 바이너리가 그린 그림**이 나오므로,
소스가 앱보다 나중이면 **거절한다**(그 전에는 성공으로 끝나 「고침이 제품에 안 보인다」로 헤맸다).
앱 로그는 `<출력>.log` 로 남는다 — 격리 HOME 은 지워지므로 그림이 이상할 때 볼 것이 그것뿐이다.

`tools/remote-scm/ssh_harness.sh` 를 **그대로 재사용한다** — sshd·키·원격 저장소를 두 벌로 만들지
않는다. 뒤에 붙이는 `KEY=VALUE` 는 앱 env 를 덮으므로 탭(`MARU_FORCE_SCM_TAB`)·펼침·지연
(`MARU_SCREENSHOT_DELAY_MS`)을 골라 찍을 수 있다.

- **격리 HOME 은 짧다**(`/tmp/maru-cap.<pid>`). 앱이 control socket 경로를
  `<HOME>/.cache/maru/ctl-<…>` 로 만드는데 그 경로가 `sun_path`(104)를 넘으면 **조용히** 못 연다.
  사용자의 진짜 `~/.cache/maru` 를 안 건드리는 이유이기도 하다 — 죽은 소켓을 남기면 나중에 진짜
  `maru ssh` 가 그것을 재사용한다.
- **세션 기록·탐색기 root 는 빈다**(격리 HOME 이라 그렇다). 도크의 그 뷰를 찍으려면 실제 HOME 이 필요하다.
- **원격 pane 은 강제한다**(`MARU_FORCE_REMOTE_SCM`). 진짜 `maru ssh` 를 태우면 셸 타이밍에 매달리는데,
  이 캡처가 보려는 것은 「원격일 때 도크가 무엇을 그리나」이지 진입 경로가 아니다. 그 아래(저장소 판정·
  원격 읽기·렌더)는 전부 제품 경로다.
- ⚠️ **영속 세션 host 를 끈다**(`session.keep-alive-after-quit = false`). 켜져 있으면 앱이 데몬에 붙는데
  그 데몬이 앱보다 낡았으면 「영속 세션 host 업데이트 결과: …」가 **모달 토스트로 도크를 덮는다.**
  이 하니스는 캡처 직전에 앱을 빌드하므로 **자주** 그 상태가 된다 — 실제로 골든이 그 자리에서 흔들렸다.

**골든으로 잰다**: `mise run macos-remote-scm-visual-golden` 한 줄로 돌린다(찍고 나서 비교한다).
`zig build test-remote-scm-visual-golden` 만 따로 돌리면 **디스크에 남아 있는 옛 캡처와 비교**되고,
캡처가 아예 없으면 **조용히 건너뛴다** — 태스크가 `MARU_REQUIRE_GOLDEN=1` 을 켜는 이유다(도크 골든과
같은 규율). 골든 갱신은 `MARU_UPDATE_GOLDEN=1` 이고, 갱신 뒤에는
[무엇이 찍혀 있어야 하는지](../tests/fixtures/golden/remote-scm/README.md)와 대조해 **눈으로 확인**한다.

캡처는 **도크 열만** 골든으로 굳힌다. 프레임의 나머지는 결정적이지 않다 — 같은 트리에서 두 번 찍어
쟀다(2026-09-14): 전체 960×600 은 **959 픽셀**이 달랐고 도크 열은 **0** 이었다. 차이는 터미널 pane
(로그인 줄의 시각·tty, 강제가 echo 한 임시 경로)과 상태바(메모리·CPU)에서 나온다.

### `/tmp` 픽스처 잔재를 거둔다 (로컬 위생)

session host 픽스처는 `/tmp/maru-<이름>-<pid>` 를 만들고 그 안에 daemon 을 띄운다. daemon 이 owner lock·
`incidents/`·manifest·소켓을 남기므로 **`rmdir` 로는 못 지우고** 그 자리가 실행마다 쌓인다.

```sh
mise run clean-tmp-fixtures            # 주인이 죽은 자리만 거둔다
sh tools/clean-tmp-fixtures.sh --dry-run   # 지우기 전에 세어 본다
```

**왜 신경 쓰는가 — 디스크가 아니라 pid 재사용이다.** 이름이 pid 라, 같은 번호를 받은 다음 실행이 «이미
채워진» 디렉터리에서 시작한다. 죽은 manifest 가 «살아 있는 host» 로 읽히거나 stale 소켓·lock 이 정리
사슬을 다른 길로 보내고, 증상은 **코드와 무관해 보이는 간헐 실패**다(진짜 결함을 flake 로 넘기거나 그
반대를 하기 쉽다).

⚠️ **`/tmp/maru-<uid>`(예: `maru-501`)는 실 세션 host 의 루트다.** 그 스크립트는 이름이 숫자뿐인 자리와
pid 를 읽을 수 없는 자리를 **건드리지 않는다** — 지우면 사용자의 살아 있는 keep-alive 세션이 통째로
사라진다. 살아 있는 pid 의 자리도 남긴다(지금 돌고 있는 테스트일 수 있다).

CI 러너는 매번 새 머신이라 이 명령이 필요 없다 — 개발 머신용이다. 실측(2026-08-25): 이 저장소를 개발하던
머신에서 21,474 개를 거뒀다.

### CR6d TCC 승인 후 하네스만 재빌드

`mise exec -- zig build build-macos-session-host-cr6c-appkit-smoke-harness`는
`zig-out/bin/maru-session-host-cr6c-appkit-smoke`만 설치한다. 제품 앱 build·staging·서명에는 의존하지 않으므로
사용자가 승인한 `/tmp/maru-macos-app/Maru.app`의 CDHash를 보존한다. 실제 실행은 정상 CR6d gate와 같은 격리
환경 및 `/tmp/maru-macos-app/session-host-cr6d-home` artifact root를 사용해야 한다. 다른 root를 사용하면 제품
캡처 경로 검증에서 실패한다. 성공은 실행 파일 exit 0만으로 판정하지 않고 summary·pixel receipt·candidate
observation artifact와 별도 strict verifier로 확인한다. `app.stderr.txt`의 publisher 오류 이름은 진단일 뿐이다.
제품 코드가 바뀌면 정상 `macos-session-host-input-continuity-smoke`로 새 앱을 staging하고 새 CDHash의 TCC 승인을
받아야 하며, 하네스 전용 명령으로 낡은 제품 앱을 검증해서는 안 된다.

## 완료 전 확인

원격 release pass-record gate를 구현할 때는 canonical codec, private APFS publication, workflow source 계약을 각각
Debug·ReleaseFast focused step으로 등록하고, 실제 GitHub artifact 표본은 병합 뒤 protected `v*` tag에서만 판정한다
(`session-host-upgrade.md` §11.100j).

```sh
zig build test-session-host-release-adapter-remote-release-pass-record
zig build test-session-host-release-adapter-remote-release-pass-file
zig build test-session-host-release-adapter-remote-release-verifier
zig build check-session-host-release-workflow
```

코드나 빌드 설정을 바꾼 PR은 기본적으로 다음을 통과해야 한다.

```sh
mise run check
git diff --check
```

문서만 바꾼 PR은 `git diff --check`를 최소 검증으로 사용한다. 다만 문서가 명령, 구조, 테스트 경로를 바꾸면 관련 명령도 함께 실행한다.

### 다른 OS의 컴파일을 로컬에서 확인한다 (크로스 컴파일)

**호스트가 아닌 OS에서만 깨지는 컴파일 오류가 있다.** 대표적으로 Zig의 **추론 error set**은 OS별로 달라진다 —
어떤 오류를 내는 코드가 한 OS에서만 살아 있으면 그 오류는 그 OS의 error set에만 들어가고, 다른 OS에서
`switch`하면 *"not a member of destination error set"*으로 **컴파일이 깨진다**. 실제로 그렇게 한 번 깨졌고
(W2 적대적 검증), 그때는 CI가 잡았다.

```sh
zig build -Dtarget=aarch64-macos        # exe + 중립 레이어의 macOS 컴파일
zig build -Dtarget=x86_64-linux         # 같은 것을 Linux로
zig build test -Dtarget=aarch64-macos   # **macOS 플랫폼 코드(L4)까지** 컴파일 — 아래
```

**셋째 줄이 중요하다.** `-Dtarget=aarch64-macos`는 build.zig의 macOS 전용 테스트 스텝을 **켜므로**
`src/platform/macos/**`가 컴파일 대상에 들어온다. 앞의 두 줄은 그러지 않는다 — exe 그래프에 macOS 소스가
아예 없어서, L4만 건드린 변경은 **통과해도 아무것도 검증하지 않는다**.

끝에 가면 `error: unable to find framework 'Foundation'`으로 **링크가 실패한다**. 그건 정상이고 무시한다 —
**컴파일 오류는 링크보다 먼저 나오므로 그 위에 다 찍힌다.** 그래서 이렇게 걸러 본다:

```sh
zig build test -Dtarget=aarch64-macos 2>&1 | grep -E '\.zig:[0-9]+:[0-9]+: error'
```

이 검사가 실제로 그 부류를 잡는지 확인했다 — 구조체 필드 이름을 일부러 옛것으로 되돌리자
`no field named 'zdotdir' in struct 'server.RuntimeSpawnParams'`가 그대로 나왔고, 그 자리는 CI가 아니면
못 봤을 자리였다(실제로 그렇게 놓친 자리를 하나 잡았다).

**한계 — 실행이 아니라 컴파일이다.** macOS 테스트의 실제 실행과 링크는 여전히 CI 몫이다.

L4(플랫폼 어댑터)나 OS 갈래(`builtin.os.tag` 분기, 호스트별 스텁, 중립 계약 필드 rename)를 건드린 PR은
**CI에 올리기 전에** 위 세 줄을 돌린다. 중립 레이어(L1~L3)만 바꾼 PR은 `mise run check`로 충분하다.


### 문서 핸들 제품 수명 검증

`mise exec -- zig build test-editor-document-runtime`은 EDOCREG1~3 제품 판정자 3개와
import sentinel 4개를 실행한다. 단일 뷰의 등록 준비 실패와 창/탭 종료 뒤 pin 수명을
빠르게 확인하며, 같은 판정자는 `zig build test-editor`에도 포함된다. 두 뷰 공유나
실제 OS 입력기 검증을 대체하지 않는다.

### 연결된 두 에디터 뷰의 내부 편집 게시

`mise exec -- zig build test-editor-shared-view`는 `SHVIEW1`~`SHVIEW18`의 실제 두 Term 제품
판정자와 import sentinel을 실행한다. `-Doptimize=ReleaseFast`로 같은 판정자를 최적화 모드에서
재검증한다. 전체 `test-editor`에도 포함한다. 공유 연결은 내부 fixture이며 사용자용 split 명령이나
OS 한국어 IME 화면 검증을 의미하지 않는다. 범위와 남은 작업은
[공유 문서 계획](plans/editor-shared-document.md)을 참조한다.


`mise exec -- zig build test-editor-shared`는 같은 창의 실제 두 pane에서 내부 공유 연결,
편집/Undo/Redo 게시·독립 선택/스크롤·원래 뷰 닫기와 할당 실패를 검증한다.
`-Doptimize=ReleaseFast`로도 실행한다. 전체 `test-editor`와 `check`에도 포함되며
공유 IME·LSP·저장·사용자 split UI 완료 또는 실제 OS 입력 증거를 대신하지 않는다.


### IME 확정 승인과 host 정산

`mise exec -- zig build test-macos-ime-ack`는 실제 editor의 읽기 전용/pending 확정 실패가
ABI에서 `key_failed`로 전달되고 유효한 재시도와 중복 확정이 한 번만 적용되는지 검증한다.
같은 gate의 `tools/test-macos-ime-ack-host.py`는 실제 Swift 메서드를 추출해 stub ABI/OS context로
실패 정산과 interaction gate를 실행하며 기본 macOS ABI 테스트에도 포함된다.
선택·marked 범위의 UTF-16 단위, 문맥 부재 시 기존 fallback, substring의 actual range와
chrome owner 불일치 거절도 검사한다. 문맥 제공 여부는 backend stub이므로 개별 검색창의
제품 연결이나 실제 TSM 후보창 성공을 증명하지 않는다.
`-Doptimize=ReleaseFast`로도 실행한다. `test-editor-shared`의 공유 IME admission 판정자는
두 뷰의 선택·문서 통지 불변과 allocation 실패 24지점의 재시도를 검증한다. 실제 OS 입력기와
후보창 검증을 대체하지 않는다.


### 공유 IME 표시와 해석 세대 회귀

`mise exec -- zig build test-editor-shared`는 실제 공유 Term의 반대 뷰 draw-list,
독립 선택·스크롤, 조합 갱신 뒤 hit snapshot 무효화와 projection 할당 실패를 검사한다.
`mise exec -- zig build test-macos-ime-ack`의 Swift 추출 하네스는 캡처된 세대가
바뀐 뒤의 insert/marked/unmark/delete 거절과 discard 재진입 차단을 실행한다.
두 step은 `-Doptimize=ReleaseFast`에서도 확인한다. 해석 경계 밖의 token 없는
직접 AppKit callback 식별, 두 뷰의 실제 GPU 화면과 한국어 HID는 별도 gate다.


`python3 tools/shared-ime-gpu/capture.py --output /tmp/maru-shared-ime-pixels-<고유명>`은
저장소 밖의 새 빈 디렉터리에 소스 스냅샷을 만들고 실제 `openSharedViewInActivePane`와
`appendPaneFrame`을 CoreText·제품 Metal readback에 연결한다. 조합 전/중/빈 marked 갱신/
확정 후의 owner·peer PNG/PPM과 source/artifact SHA-256 manifest를 남긴다. 스냅샷만
수정하며 등록된 앱·TCC·입력 소스를 바꾸지 않는다. 별도 뷰별 offscreen 프레임이므로
동시에 열린 두 pane의 실제 OS 입력 화면을 증명하지 않는다. `cancelled` 단계는 빈
marked 갱신이며 OS 취소를 관측했다는 뜻이 아니다.


### 실제 한국어 HID와 공유 입력 대상 전환

`mise run macos-editor-ime-late-focus-smoke`는 같은 fixture 문서의 두 일반 편집기
Term을 열고 실제 두벌식 HID로 A의 `가` 조합 → Cmd+Option+]로 B 전환 →
B의 `나` 조합 → Cmd+Option+[로 A 복귀를 실행한다. 문서의 한 번 적용,
A의 독립 caret 보존, 전환 후 600ms 동안 문서·선택 불변과 저장 바이트를 검사한다.
준비는 opt-in debug fixture이며 조합 callback과 전환 chord를 직접 주입하지 않는다.
창을 활성화하고 입력 소스를 일시 변경하며 종료 시 기존 소스를 복원한다.
`/tmp/maru-editor-ime.*`의 summary와 stderr가 해당 실행의 증거다.
`MARU_IME_DEBUG=1`은 guard 이전 callback 도착/승인 여부, 단조 시각,
현재 owner와 세대, 캡처된 해석 세대, 해석 시작/종료와 확정 승인을 기록한다.
전환 뒤 자연 callback 관측 수가 0이면 입력 전환 회귀 통과이며,
발생원 토큰 없는 늦은 OS callback 자체의 재현·격리 완료를 뜻하지 않는다.


### 공유 뷰별 검색

`zig build test-editor-shared-find`는 공유 일반 편집기의 검색 슬롯 교환·독립 결과·닫힘 ⌘G,
문서 편집 뒤 비활성 frame 강조·스크롤 불변, 검색 IME와 종료 정산을 검사한다.
`-Doptimize=ReleaseFast`에서도 실행한다. 기본 `test-editor-shared`와 제품 에디터 검사에도
포함되며 새 split UI나 검색 이력의 workspace 복원을 검증하는 gate는 아니다.

`python3 tools/shared-ime-gpu/capture.py --scenario find --output /tmp/maru-shared-find-<고유명>`은
검색 전/서로 다른 검색/공유 편집 후/source 검색 닫힘을 각 뷰의 제품 Metal PNG로 기록한다.
정본 revision·뷰별 match 수와 source/artifact SHA-256을 검사한다. 기본 `--scenario ime`도 유지한다.

### 공유 뷰 접힘·스크롤 판정

`mise exec -- zig build test-editor-shared-anchors`는 수동 공유 뷰의 접힘 매핑·스크롤 앵커·
provider 갱신·준비 할당 실패를 집중 실행한다. ReleaseFast는 `-Doptimize=ReleaseFast`를 붙인다.
같은 판정자는 `test-editor-shared`와 전체 editor 집계에도 포함된다.

### 심볼 피커 미리보기와 대상 수명

심볼 피커의 필터·형제 목록·문서/뷰 대상 수명·현재 pane 미리보기는 `mise exec -- zig build test-editor-symbol-picker`로
집중 검증한다. `-Doptimize=ReleaseFast`도 같은 판정자를 실행하며 전체 `test-editor`에 포함된다.
구현 범위는 [심볼 미리보기](plans/editor-symbol-preview.md)를 따른다.
실제 AppKit 키 입력과 Metal 캡처는 `python3 tools/symbol-preview-app/run.py`로 실행한다.
별도 소스 사본·HOME에서 빌드하며, PNG와 관측 로그·manifest를 출력한다. 한국어 단계는
NSTextInputClient 콜백 주입이며 실제 OS 입력 소스/HID 검증과 구분한다.

### 공유 편집기 pane 분할 내부 판정

`mise exec -- zig build test-editor-shared-split`는 셸 없는 공유 pane 준비·접힘 복사·
할당 실패의 트리/포커스 보존·마지막 뷰 닫기·최근 사용 뷰 선택을 검사한다.
ReleaseFast는 `-Doptimize=ReleaseFast`를 붙인다. 같은 판정자는 공유 및 전체 editor 집계에 포함된다.
사용자 명령·workspace 포맷·재시작 복원·실제 두 pane GUI/OS IME 증거는 이 gate의 범위가 아니다.

### 에디터 복원 metadata codec과 크기 측정

- `mise exec -- zig build test-editor-restore-codec`: 플랫폼 중립 codec의 9개 판정자. Debug/ReleaseFast에서 실행한다.
- `mise exec -- zig build perf-editor-workspace-state -Doptimize=ReleaseFast`: 10개 metadata 부하 시나리오의 raw bytes·요청 할당 peak·encode/parse+validate 시간. 실제 RSS·본문·host 사본·disk I/O는 제외한다.
- 제품 capture/restore는 `mise exec -- zig build test-editor-recovery-restore`로 검증한다. 로컬 ID 백업·공유/독립 뷰·실패 보존과 별도 프로세스 재실행을 포함한다. AppKit 화면 검증과는 구분한다.
- checkpoint 밖의 백업 발견·별도 문서 복구는 `mise exec -- zig build test-editor-backup-discovery`로 검사한다. 격리된 제품 AppSession에서 백업 뒤 SIGKILL하고 새 프로세스로 재검색하는 판정도 포함하며, `test-macos-only`에 연결한다. 화면은 `mise exec -- zig build macos-app-bundle` 뒤 `python3 tools/capture-editor-backup-discovery.py`로 격리 촬영한다. 물리 키보드/OS IME 시험과는 구분한다.
- clean open 교차 비용 측정: `MARU_MEASURE_EDITOR_RECOVERY=1 mise exec -- zig build test-editor-recovery-restore -Doptimize=ReleaseFast`. 기본 검사에서는 시간 측정을 건너뛴다. 정책과 범위는 [제품 연결 결과](plans/editor-recovery-integration.md)를 따른다.

`python3 tools/perf/workspace_host_impact.py`는 macOS host의 실제 capture/read 본문을 추출해
Zig ABI 실패를 주입하고 1/16/64 MiB 전체 읽기 RSS를 측정한다. AppKit GUI·제품 에디터 OOM·복원 E2E는
포함하지 않는다. 결과와 한계는 [공유 복원 계획](plans/editor-shared-restore.md#남은-전체-저장읽기-영향-실행-확인)에 기록한다.

`python3 tools/perf/workspace_storage_compare.py`는 단일 파일/세대 참조 sidecar의 5회 I/O 비교,
6개 SIGKILL 지점, 표시 준비 실패, host 사본과 UTF-8 등가성을 실험한다. 제품 포맷이 아니다.
기존 codec 단독 측정은 아래 명령을 사용한다. 인수는 창 수이며 기본은 64다.

```sh
mise exec -- zig build-exe -O ReleaseFast --dep session -Mroot=tools/perf/workspace_model_size.zig -Msession=src/session.zig -lc -femit-bin=/tmp/maru-workspace-model-size
/usr/bin/time -l /tmp/maru-workspace-model-size 64
```

범위·제외·판단은 [저장 구조 비교](plans/editor-shared-restore.md#저장-구조-비교-실측과-판단-갱신)를 따른다.

제품 workspace host 판정: `zig build test-macos-workspace-capture test-macos-workspace-read`.
macOS에서는 각각 20/9개 함수 본문 실행 판정이며 기본 `test`와 `test-macos-only`에도 연결돼 있다.
실제 앱 읽기 실패의 원본 보존은 앱 bundle을 빌드한 뒤
`python3 tools/test-workspace-read-failure-app.py`로 검사한다. 모두 격리된 fixture를 사용한다.

읽기 후보의 반례/실측: `python3 tools/test-workspace-chunked-read.py`.
표시 scratch 실패 실험과 실제 C2 게시 비용은 다음 opt-in 명령을 사용한다.

```sh
mise exec -- zig build-exe -O ReleaseFast --dep session -Mroot=tools/perf/editor_workspace_failure.zig -Msession=src/session.zig -lc -femit-bin=/tmp/maru-editor-workspace-failure
/tmp/maru-editor-workspace-failure
mise exec -- zig build-exe -O ReleaseFast --dep checkpoint_file -Mroot=tools/perf/workspace_publish.zig -Mcheckpoint_file=src/platform/macos/workspace_checkpoint_file.zig -lc -femit-bin=/tmp/maru-workspace-publish
```

C2 도구의 인수는 private parent 경로·bytes·`warm` 또는 `rearm`이다. 고정 leaf에 쓰므로 사용자 저장
경로에 실행하지 않고 새 임시 폴더를 사용한다. 제품/실험 범위는
[제품 host 검증](plans/editor-shared-restore.md#제품-host-검증과-재현-결함-수정)을 따른다.

workspace 손상 입력의 실제 앱 보존 검사를 20개 반례로 확장하려면
`python3 tools/test-workspace-read-failure-app.py --extended --report /tmp/maru-workspace-hostile-20.json`을
사용한다. 빌드된 앱을 사용하며 각 회차에 독립 test home을 만든다. 전체 suite 20회 반복이나
새 공유 뷰 재시작 복원 검증으로 집계하지 않는다.

복구 백업 보존의 제품 집중 검사:
`zig build test-editor-untitled test-editor-recovery-window test-editor-shared test-editor-shared-split test-editor-document-runtime -j2`.
창 복원 집중 step은 기존 app-host ABI 전체 gate에 포함된 성공/실패 apply 판정자를 빠르게
실행한다. 복구 백업의 보존·재백업·저장/버리기 정리와 shared 수명을 구분해 판정한다.


### 복구 ID와 필수 신원 codec

`mise exec -- zig build test-editor-recovery-codec`는 ID 문법/filename, 문서 소유와 registry
중복/OOM, backup v2의 필수 metadata·헤더 분리·UTF-8/크기 상한과 문서 descriptor의
필수 ID/참조 검증을 실행한다. RECID/RECB 9개와 공통 test 블록을 포함한 30개 및
workspace codec 9개를 exact-count한다. `-Doptimize=ReleaseFast`에서도 실행한다.
제품 writer 전환이나 실제 restart 완료를 뜻하지 않는다.

### 복구 ID 예약 후보의 파일·프로세스 실험

일반 사용자 권한의 macOS에서 실행한다. 실제 `OwnerLease`와 `std.Io.File.Atomic`,
backup v2 codec을 사용하는 후보 어댑터를 독립 임시 디렉터리에서 비교한다.

```sh
mise exec -- zig build test-editor-recovery-reservation -j2
mise exec -- zig build perf-editor-recovery-reservation -Doptimize=ReleaseFast -j2
```

두 번째 명령은 같은 실패 판정에 후보별 64개 시간 표본을 더해 JSON으로 출력한다.
오류 판정은 macOS의 기본 `test`와 `test-macos-only` CI에 연결한다. 시간 측정만 opt-in이며
CI 성능 예산에는 추가하지 않는다.
제품 backup/restore 호출부와 사용자 데이터는 사용하지 않는다. [실측 범위와 결과](plans/editor-recovery-reservation.md)를 따른다.

### 도크 아웃라인

```sh
mise exec -- zig build test-editor-outline
python3 tools/editor-outline-app/run.py --output /tmp/maru-outline-app-new
```

[아웃라인 계획](plans/editor-outline.md)의 모델·기하·문서 수명 검사와 실제 앱 Metal 캡처다. 출력 폴더는 저장소 밖의 새 빈 폴더여야 한다.

Unicode 검색 접기 집중 검증: `mise exec -- zig build test-search-case-fold -Doptimize=ReleaseFast`. `SCF1~3`이 전체 scalar의 표 탐색·편집용 변환 분리·터미널 실제 셀 검색을 확인한다. 표 재생성은 `python3 tools/generate-search-case-fold.py references/unicode/17.0.0/CaseFolding.txt`이며 공식 데이터의 SHA-256이 일치해야 한다.

커서 활동 집중 검증: `mise exec -- zig build test-editor-caret-activity test-editor-caret-activity-regressions`.
CBL1~8과 import 네 개, 총 12개가 숨은 커서의 즉시 표시·주기 초기화·불투명도와 무관한 활동의
비초기화를 검사한다. 회귀 게이트는 이동·Undo·선택·열/추가 커서·구조적 선택·비교·병합·찾기·
직접 IME와 재시도 경로를 실행한다. `-Doptimize=ReleaseFast`로 같은 검사를 반복할 수 있다.
실제 앱 검증: `python3 tools/editor-caret-activity-app/run.py --output /tmp/maru-caret-activity-new`.
출력은 비어 있는 저장소 밖 디렉터리여야 한다. 격리 사본에서 고정 웹 의존성을 설치하고 앱을
빌드한 뒤 AppKit keyDown, 제품 타이머, Metal readback으로 이동·멀티커서·Shift 선택 직후 표시와
이후 자연 깜빡임을 검사한다. PNG·로그·소스/바이너리 해시를 남긴다. 물리 HID·실제 한국어 입력기
검증은 아니다. 이 하네스로 빌드한 앱만 `--app`으로 재사용한다.
타이핑 Undo 집중 검증: `mise exec -- zig build test-editor-typing-undo test-editor-typing-regressions`.
`test-editor-typing-undo`는 TYPE_UNDO1~3과 import 판정자 네 개, 총 7개를 실행한다.
Undo 배열을 꽉 채운 뒤 재할당의 제자리 확장을 막고 할당 실패를 순차 주입해,
본문·전체 선택·Undo/Redo·항목 ID·공유 뷰를 보존하는지 검사한다. ASCII·한글·괄호·직접 IME,
읽기 전용·ID 고갈, 조합 추적 보존과 재시도, 이력 ID 고갈 시의 괄호 건너뛰기를 포함한다.
`test-editor-typing-regressions`는 EDIT·UNDO·AID·IME_DIRECT_MULTI·IME_RETRY·IME_DELETE
판정자, 공유 뷰 할당 실패 회귀와 import 판정자 네 개, 총 53개를 실행해 연속 입력 묶음·자동 괄호·다중 커서·IME 재시도를 검사한다.
ReleaseFast는 같은 명령에 `-Doptimize=ReleaseFast`를 붙인다. 모델 호출 검증이며 실제 입력기·HID·
OS 전체 메모리 부족을 재현한 결과로 해석하지 않는다.

삭제 Undo 집중 검증: `mise exec -- zig build test-editor-delete-undo -Doptimize=ReleaseFast`.
`DEL1~7`과 익명 import 판정자 4개, 총 11개다. 문자·단어·줄 경계의 앞/뒤 삭제에 순차 할당 실패·
ID 고갈·읽기 전용을 적용해 본문·전체 선택·기존 이력을 검사하고, UTF-8·삭제 묶음·뷰 간 Undo/Redo를 확인한다.
Debug 검증은 `-Doptimize=ReleaseFast`를 생략한다. 실제 OS/HID/IME 검증은 별도다.

붙여넣기 Undo 집중 검증: `mise exec -- zig build test-editor-paste-undo -Doptimize=ReleaseFast`.
`PASTE1~11`과 익명 import 판정자 4개, 총 15개다. 일반·조각 분배·줄 단위 붙여넣기의 순차 할당
실패·ID 고갈·읽기 전용 거절과 전체 선택·기존 이력 보존, 뷰 간 Undo/Redo를 확인한다.
Debug에서는 `-Doptimize=ReleaseFast`를 생략한다. 실제 시스템 클립보드/HID 검증은 별도다.

줄 조작 Undo 집중 검증: `mise exec -- zig build test-editor-line-undo -Doptimize=ReleaseFast`.
`LN`·`LNM`·`CMT`·`LNOOM1`과 익명 import 판정자 4개, 총 32개다.
복제·삭제·이동·들여쓰기/내어쓰기·주석·들여쓰기 Enter의 실패 보존과 기존 caret 배치를 검사한다.
Debug 검증은 `-Doptimize=ReleaseFast`를 생략한다. OS 전체 OOM이나 실제 키 입력 검증은 별도다.

충돌 선택 집중 검증: `mise exec -- zig build test-editor-conflict-choice -Doptimize=ReleaseFast`.
`CFL1~19`와 익명 import 판정자 4개, 총 23개를 실행한다. 실제 git 충돌·diff3·빈 쪽·여러 구간·
클릭·기존 커서 유지와, 네 가지 선택의 순차 할당 실패·기존 Undo/Redo 보존을 확인한다.
Debug에서는 같은 명령의 `-Doptimize=ReleaseFast`를 생략한다. OS 전체 OOM·실제 HID/IME 검증은 별도다.

문서 전체 정규식 집중 검증: `mise exec -- zig build test-editor-document-regex -Doptimize=ReleaseFast`. `FND35~41`과 `EDREG1~6`가 문서 앵커·원문 CRLF 캡처·여러 줄 강조·치환·Undo·공유 변경 후 재검색을 검사한다. `EDREG6`은 단일·전체 치환의 순차 할당 실패, 기존 Undo/Redo 보존, 선택 없음, ID 고갈과 읽기 전용 거절도 확인한다. 제품 Metal 읽기는 `python3 tools/shared-ime-gpu/capture.py --scenario regex --output /tmp/maru-document-regex-<고유명>`으로 격리 실행한다.

VS Code 기본 검색 경계의 opt-in 오라클: `node tools/editor-project-search/vscode-oracle.mjs zig-out/bin/maru-project-search-probe references/vscode/search-policy/textModelSearch.ts zig-out/vscode-search-oracle-<새이름>`. 지정한 read-only reference의 실제 Searcher를 Node 24+의 TypeScript 변환으로 실행한다. reference는 자동 설치하지 않으며 기본 CI/제품 의존성이 아니다. 공통 문법·단일 줄·기본 단어 구분자에 한정한다. 제품 Metal 캡처는 `python3 tools/shared-ime-gpu/capture.py --scenario word --output zig-out/vscode-search-word-<새이름>`이다. [승인 정책과 검증 범위](plans/editor-search-policy.md)를 본다.


### 공유 뷰의 실제 AppKit 닫기 검증

`python3 tools/shared-restore-app/run.py --close-views --output <새 빈 디렉터리>`는
공유 dirty 문서를 정상 종료/복원한 뒤 Cmd+W로 한쪽을 닫고 마지막 닫기 취소,
Cmd+S 후 마지막 닫기를 검사한다. 부모가 첫 닫기 뒤 백업 본문을 확인하기 전에는
다음 닫기를 진행하지 않는다. 저장 바이트·백업 정리·관측 상태와 실제 Metal 캡처를
manifest에 남긴다. 로컬 합성 NSEvent이며 실제 한국어 HID는 별도 `--live-ime`다.
배포 코드나 사용자 데이터를 바꾸지 않는 opt-in 소스 사본 검사다.

공유 복원 판정자 자체의 회귀 검사는 `python3 tools/shared-restore-app/test_runner.py`
및 `python3 -O tools/shared-restore-app/test_runner.py`로 실행한다. 잘못된 관측,
백업 누락·중복·본문 손상, 실패한 자식의 종료/회수, 외부 Git 환경변수의 격리를
검사한다. 제어용 자식은 실제 AppKit/Metal 증거가 아니다.

`python3 tools/shared-restore-app/run.py --ime-close --output <새 빈 디렉터리>`는
공개 공유 분할로 만든 두 pane에서 실제 두벌식 A→B 조합 뒤 HID Cmd+W로 composing
peer를 닫는다. 생존 뷰의 본문 `L가 R나`·커서 byte 4·뷰 하나·저장 후 clean/백업 정리를
독립 backend probe와 부모 프로세스로 확인한다. 재시작 검사는 이 옵션에 포함하지 않는다.
앱은 격리 사본으로 빌드하고 입력 소스를 복원한다. `--app`에는 동일 하네스로 빌드한 앱을
재사용할 수 있다. 도착 로그가 없는 이전 빌드는 실제 IME 판정에서 거부한다.

`python3 tools/shared-restore-app/test_ime_handoffs.py`는 관측 tick 이전/이후의 callback
arrival, 기존/새 owner와 다음 정상 키의 콜백을 구분하는 분석기를 검사한다.
분석기의 `new_owner_arrivals`는 handoff 구간의 새 owner 도착 수다. AppKit 콜백에 원래
트랜잭션 ID가 없으므로 이 숫자만으로 이전 owner의 stale callback이라고 판정하지 않는다.
값 0도 자연 발생한 늦은 콜백을 처리할 수 있다는 증거로 세지 않는다.

`python3 tools/shared-restore-app/run.py --ime-candidate --output <새 빈 디렉터리>`는
실제 두벌식 `한`의 한자 후보창을 확인한 뒤 공유 pane A→B→A로 전환한다.
`--ime-close`를 함께 주면 두 번째 후보창을 연 상태에서 HID Cmd+W로 peer를 닫는다.
실제 앱의 화면 기록 권한이 필요하며, 권한이 없거나 후보창을 입증하지 못하면 실패한다.
2026-10-07 수정 빌드의 전환·닫기 gate는 각각 5회 통과했다. macOS가 첫 후보
`韓`으로 변환하므로 저장 본문은 `L韓 R韓`으로 검사한다. `test_candidate_artifact.py`는 별도 메타데이터 판정자 검사이며 OS 재현 증거가 아니다.

후보 GUI 검증은 `gui_launch.py`가 같은 서명의 앱을 캐시에 보존하고 현재 UID의 GUI
domain에 임시 job을 등록해 LaunchServices로 실행한다. 입력/HOME/config/state는 계속
격리하며 실제 HOME으로 권한 문제를 우회하지 않는다. 원격 직접 실행은 TCC가 SSH
wrapper에 귀속시킬 수 있다. 출력은 `~/.cache/...` 같은 보호 폴더 밖의 새 빈 경로를
지정한다. job은 종료 후 제거되고 실제 앱의 UID·실행 경로·시작 시각으로 종료 대상이
고정된다. `python3 tools/shared-restore-app/test_gui_launch.py`는 이 소유권/수명 검사다.

## 프로젝트 검색 worker

- `mise run test-macos-project-search-worker`: 실제 backend API·helper·불변 모델·취소·부분 결과 fixture.
- `zig build test-editor-project-search -Doptimize=ReleaseFast`: 요청 세대·점유·예산·argv/JSON/분할 판정자.
- 실행 증거와 제품 연결의 남은 gate는 [worker 계획](plans/editor-project-search-worker.md)을 따른다.

여러 root 프로젝트 검색: `mise exec -- zig build test-macos-project-search-roots test-editor-project-search-owner`.
ReleaseFast는 `-Doptimize=ReleaseFast`를 추가한다. 후보 합집합·전체 상한·AppSession root 사본을 확인하며
검색 도크/실제 OS IME를 대체하지 않는다. opt-in 측정은 `tools/editor-project-search/roots-measure.py`와
[여러 root 계획](plans/editor-project-search-roots.md)을 따른다.

LSP 신뢰 관리의 canonical 명령은 `maru editor lsp trust list|revoke|forget|log …`이며,
기존 `maru lsp …`는 동일한 parser와 request 실행 경로를 쓰는 호환 별칭이다.
`maru editor lsp --help`와 기존 별칭의 도움말은 canonical 사용법을 표시한다.

프로젝트 바꾸기 미리보기 판정: `mise exec -- zig build test-editor-project-replace-preview` ([범위](plans/editor-project-replace-preview.md)).

검색 결과 탭·할당 실패·읽기 전용 diff 탭 판정도 `mise exec -- zig build test-editor-project-replace-preview`에 포함된다([계약](plans/editor-project-search-pane.md)).
### CLI 실패 계약 회귀 검증

`zig build test-cli-failure-contract`는 trace 인자 상한과 sessions/browser 응답 outcome을
검증하며 전체 `zig build test`에도 포함된다. 실제 process 검증은 `zig build test-cli-failure-process` 또는 `zig build` 후
`python3 tools/test-cli-failure-contract.py --repeat 5`로 실행한다. private HOME/cache,
fake Unix socket과 sentinel 파일을 사용해 잘못된 인자의 파일 보존, 오류 exit 1, 정상
설치·trace 출력·빈 결과의 성공을 대조한다. macOS/POSIX의 opt-in 검증이다.

`maru trace --help`와 `maru trace anonymize --help`는 exit 0 안내이며 `-h`도 지원한다.
`anonymize <input.trace> [output.trace]` 뒤 초과 인자는 read/write 이전에 exit 1로 거부한다.

`zig build test-macos-control-socket`은 macOS의 실제 소켓 왕복과 CLI 응답 렌더 테스트를
직접 실행한다. 전체 test 및 macOS-only suite에도 기존대로 포함된다.

`maru browser`의 대상 옵션은 한 호출에서 한 번만 지정한다. 같은 ID 반복과
`--surface N`/`--surface=N` 혼용 반복도 요청 전송 전에 exit 1이다.
`test-cli-failure-contract`와 실제 process 검증은 대상이 필요한 17개 verb를 대조한다.

`maru browser … --out`의 새 파일·자리·숨은 이름 규칙([§9.6 「`--out` 규칙」](control-plane-browser.md))은
`test-cli-failure-contract`가 순수 판정(`src/cli/out_path.zig`)과 실제 파일 시스템(`/tmp` 아래 시험 폴더 — `.zig-cache` 는 점
조각이라 쓰지 않는다)으로, 실제 process 검증이 앱 없이 다섯 명령·`maru mcp` 의 거절, 가짜 소켓이 있어도 연결하지 않음,
가짜 소켓으로 받은 본문의 0600 새 파일과 실패 시 파일 없음, `network-request` 의 임시 폴더 한정(임시 뿌리가 아닌 `/usr/bin` 을 현재 폴더로 — `/tmp` 뒤에 숨지 않게)을 대조한다.

프로젝트 바꾸기 열린 문서 단일 파일 적용·자동 저장·Undo·공유 뷰·할당 실패 판정: `mise exec -- zig build test-editor-project-replace-apply` ([범위](plans/editor-project-replace-apply.md)). macOS 전용 CI에도 연결한다. 실제 버튼·완료 알림·Esc 후 Cmd+Z·Cmd+S는 `python3 tools/editor-project-search-app/run.py --replace-apply --disk-files 2`로 제품 AppKit/Metal 경로에서 검사한다.

디스크 단일 파일 바꾸기(S4b)의 실제 AppKit 버튼→자동 저장→Undo→재저장은
`python3 tools/editor-project-search-app/run.py --replace-disk-apply --disk-files 2`로 검사한다.
도메인/OOM 판정은 기존 `zig build test-editor-project-replace-apply`에 포함한다.

`python3 tools/test-editor-project-replace-disk-adversarial.py --output <새 빈 디렉터리>`는
격리 소스에서 디스크 적용의 원문·입력·root·화면 갱신 보호 변이와 정상/등가/복원 대조를 실행한다.

`python3 tools/editor-project-search-app/run.py --replace-ime-refuse --disk-files 2`는
완료한 검증 worker의 수확을 진행 프레임 뒤로 늦추고 IME 확정 대기를 주입한다.
진행→충돌 화면의 실제 Metal 캡처와 원래 문서·모든 디스크 파일의 bytes 보존을 판정한다.
물리 OS IME 입력·후보창 검증은 아니다.

여러 문서 Undo/Redo의 사전 준비·할당 실패·실제 항목 ID 판정:
`mise exec -- zig build test-editor-history-step` (Debug/ReleaseFast).
`python3 tools/test-editor-history-step-adversarial.py`는 격리된 컴파일 가능한 보호 변이와 정상/복원 대조를 실행한다.
제품 UI/공유 게시 연결 범위는 [사전 준비 계획](plans/editor-history-transaction.md)을 따른다.

연결된 열린 문서 편집·Undo/Redo·공유 게시·할당 실패 판정:
`mise exec -- zig build test-editor-linked-history` (Debug/ReleaseFast).
`python3 tools/test-editor-linked-history-adversarial.py`는 실제 모델에 컴파일 가능한 결함과 동등/복원 대조를 실행한다.
`python3 tools/editor-linked-history-app/run.py`는 격리 앱의 AppKit 입력·Confirm 버튼·Metal PNG를 검증한다.
범위와 자동 저장/다른 창의 한계는 [연결 이력 계획](plans/editor-history-transaction.md)을 따른다.

프로젝트 바꾸기 배치 선택 명세·입력 수명·중복·전체 Plan·준비 실패 정산 판정:
`mise exec -- zig build test-editor-project-replace-batch` (Debug/ReleaseFast).
`python3 tools/test-editor-replace-batch-adversarial.py`는 격리 명세의 컴파일 가능한 결함과 정상·동등·복원 대조를 실행한다.
이 게이트는 actor 편집·저장·UI 완료 판정이 아니다([현재 범위와 후속 정책](plans/editor-project-replace-batch.md)).

프로젝트 바꾸기의 열린 모델 전체 반영·파일별 CAS 저장·연결 Undo·준비 실패 판정:

```sh
mise exec -- zig build test-editor-project-replace-batch-apply
mise exec -- zig build test-editor-project-replace-batch-apply -Doptimize=ReleaseFast
python3 tools/test-editor-replace-batch-apply-adversarial.py
```

이 게이트는 실제 AppSession API를 검증한다. 닫힌 파일 배치는
[배치 계획](plans/editor-project-replace-batch.md)의 후속 단계이며 GUI 완료를 의미하지 않는다.

불변 snapshot 배치 worker의 소유권·완료 뒤 취소·caller 조기 종료·전체 준비 실패 판정:

```sh
mise exec -- zig build test-editor-project-replace-batch-worker
mise exec -- zig build test-editor-project-replace-batch-worker -Doptimize=ReleaseFast
python3 tools/test-editor-replace-batch-worker-adversarial.py
```

worker API만 검사하며 실제 검색 UI의 시작/적용은 아래 제품 연결 gate로 확인한다.
물리 IME·OS thread spawn 실패 주입은 포함하지 않는다.


전체 결과 배치 UI 연결과 실제 제품 캡처:

```sh
mise exec -- zig build test-editor-project-replace-batch-ui test-editor-project-search-dock
mise exec -- zig build test-editor-project-replace-batch-ui -Doptimize=ReleaseFast
python3 tools/test-editor-replace-batch-ui-adversarial.py
python3 tools/test-editor-replace-batch-ui-adversarial.py --save-retry
python3 tools/editor-project-search-app/run.py --replace-batch-save-retry --disk-files 2 --count 20
python3 tools/editor-project-search-app/run.py --replace-batch --disk-files 2 --count 20
```

`--batch-open-files 32`는 열린 문서 수 실측, `--window-size 640x480 --render-scale 2000`은
좁은 2× 화면이다. build한 하네스 앱은 `--app <binary>`로 재사용할 수 있다.
수집/준비/동기 적용 시간·Plan bytes/행과 앱 RSS를 manifest에 기록한다.
범위와 물리 OS 검증 경계는 [UI 계획](plans/editor-project-replace-batch-ui.md)을 따른다.

닫힌 파일 배치의 읽기 준비·물리 신원·별칭·점유·재검증 판정:

```sh
mise exec -- zig build test-editor-project-replace-batch-disk
mise exec -- zig build test-editor-project-replace-batch-disk -Doptimize=ReleaseFast
python3 tools/test-editor-replace-batch-disk-adversarial.py
```

[배치 계획](plans/editor-project-replace-batch.md)의 준비 API만 검증한다. 비활성 모델 로드·제품 배치 적용은 포함하지 않는다.

닫힌 파일의 비활성 문서 준비·수명·파일 항목 예약 판정:

```sh
mise exec -- zig build test-editor-project-replace-batch-load
mise exec -- zig build test-editor-project-replace-batch-load -Doptimize=ReleaseFast
python3 tools/test-editor-replace-batch-load-adversarial.py
```

[배치 계획](plans/editor-project-replace-batch.md)의 Staged API만 검사한다. pane 게시·제품 배치 편집은 후속이다.

혼합 모델/disk 배치의 전체 준비·commit·pane 게시·저장 판정:

```sh
mise exec -- zig build test-editor-project-replace-batch-coordinator
mise exec -- zig build test-editor-project-replace-batch-coordinator -Doptimize=ReleaseFast
python3 tools/test-editor-replace-batch-coordinator-adversarial.py
```

[배치 계획](plans/editor-project-replace-batch.md)의 coordinator API를 검사한다. 혼합 worker·제품 전체 바꾸기 UI는 후속이다.

### 혼합 source 배치 worker

`mise exec -- zig build test-editor-project-replace-mixed-worker`와 같은 gate의
`-Doptimize=ReleaseFast`는 모델 snapshot·닫힌 disk Read의 전체 준비와 소유권을 검사한다.
`python3 tools/test-editor-replace-mixed-worker-adversarial.py`는 격리 사본에서 hash·점유·취소·
혼합 총량·source 보호를 제거한 결함과 정상·동등·복원 대조군을 실행한다.
제품 전체 바꾸기 UI 연결과 실제 OS thread spawn 실패 주입은 이 gate의 범위 밖이다.

### 프로젝트 결과 전체 바꾸기 UI

`zig build test-editor-project-replace-batch-ui` (Debug/ReleaseFast)는 열린 문서와 닫힌 파일을 함께
수집·미리보기·적용하는 제품 UI의 RPBU1~9을 검사한다. 닫힌 파일은 더 이상 제외하지 않는다.
`python3 tools/editor-project-search-app/run.py --replace-batch --disk-files 2 --count 20`는 실제 AppKit mouse와
Metal readback에서 네 파일 저장·연결 Undo·다시 저장을 검사한다.
`--window-size 640x480 --render-scale 2000`은 좁은 도크 검증이며 물리 한글 HID의 증명은 아니다.

- 프로젝트 바꾸기 선택: `mise exec -- zig build test-editor-project-replace-batch-ui test-editor-project-search-dock`.
  `-Doptimize=ReleaseFast`도 검사한다. `python3 tools/test-editor-replace-batch-ui-adversarial.py --selection`은
  선택 범위·source 포함·빈 대상 제외·선택 개수 변이를 정상/복원 대조군과 비교한다.

- 프로젝트 바꾸기 적용/저장 실측: `python3 tools/editor-project-search-app/run.py --replace-batch --disk-files 2 --count 20 --optimize ReleaseFast --timeout-seconds 180`으로 계측 앱을 만든다.
  같은 앱으로 `python3 tools/editor-project-search-app/measure.py --app <maru-macos-app> --output <저장소 밖의 새 보존 경로> --repetitions 3`을 실행한다.
  파일 수·본문 크기·지연 주입·main queue 대기·전체 앱 RSS를 분리한다. [실측 해석과 한계](plans/editor-project-replace-performance.md)를 따른다.

- 로컬 저장 분리: `mise exec -- zig build test-editor-local-save test-editor-project-replace-batch-ui` (Debug/ReleaseFast). `python3 tools/test-editor-local-save-adversarial.py`는 정상/복원과 저장 보호 결함을 실제 실행으로 대조한다.

### 로컬 저장 worker 기반

`mise exec -- zig build test-editor-local-save`는 동기 준비/완료와 worker의 실제 파일 쓰기·CAS 실패·재편집·소유권·join을 함께 검사한다. `-Doptimize=ReleaseFast`도 같은 검사를 실행한다. 사용자 경로 연결 상태와 미결 정책은 [비동기 연결 계획](plans/editor-local-save-async.md)을 따른다.

`python3 tools/test-editor-local-save-worker-adversarial.py`는 worker의 실제 실패 경로와 정상/복원 대조군을 격리 사본에서 실행하고 결과 JSON과 로그를 출력한 임시 디렉터리에 남긴다.

로컬 저장 gate에는 LSAVEQ1~6의 요청 큐·완료 승인·성공 CAS 기준 인계·실패 보존·예산·대상 수명 검사도 포함된다. 일반 로컬 문서의 사용자 저장 연결 범위와 남은 단계는 [비동기 저장 계획](plans/editor-local-save-async.md)을 따른다.

`python3 tools/test-editor-local-save-queue-adversarial.py`는 성공 기준 인계 누락·실패 기준 인계·오래된 요청 합류·실행 중 예산 누락·대상 epoch 무시·동적 큐에 임의 상한 추가·worker 시작 실패 이유 유실의 변이를 격리 사본에서 실제 실행해 검출하고 정상/복원 대조군을 확인한다.

SSH mixed 재접속 검증은 `python3 tools/test-remote-agent-native.py --cli zig-out/bin/maru --frames-output /tmp/remote-native-wire`로 실행한다(명령은 한 줄로 입력).
소유 ControlMaster 중단·단절 중 v1/v2 훅 기록·새 연결 resume를 검사한다.
`zig build test-remote-agent-log-profile -Dremote-native-frames=/tmp/remote-native-wire.reconnect`
로 복구 wire의 AppSession 배지·캡처 봉인을 검사한다. 자동 GUI 재시도 스케줄러와
셸 wrapper 자체의 재접속 검증은 포함하지 않는다.

제품 자동 SSH 재접속: `mise exec -- zig build test-remote-agent-automatic-reconnect`.
`-Doptimize=ReleaseFast`도 같은 검사를 실행한다. 소유 loopback sshd에서 실제 CLI wrapper와
AppSession drain/재시도/spawn 경로를 검사하며 사용자 SSH 설정과 실행 중 세션은 바꾸지 않는다.
macOS의 `/usr/sbin/sshd` 실행이 가능한 환경에서 opt-in으로 실행한다. OS 화면 검증은 아니다.

### 일반 로컬 사용자 저장 비동기 연결

`mise exec -- zig build test-editor-local-save test-editor-save-pipeline test-editor-save-conflicts test-editor-project-replace-batch-ui -j4`와 `-Doptimize=ReleaseFast`는 요청 수명과 사용자 키 dispatch·code action/LSP·외부 format·기존 배치 저장 계약을 검증한다. `python3 tools/test-editor-save-command-adversarial.py`는 BOM 기준 혼동·동기 저장 순서 장벽 누락·오버레이 선점·닫힌 모델 완료 누락·조기 저장 성공 안내를 실제 테스트 실패와 정상/복원 대조군으로 검증한다. 헤드리스 판정은 실제 AppKit/물리 IME와 전체 batch 응답 개선을 대신하지 않는다. `zig build macos-editor-save-conflict-smoke`는 제품 ⌘S·충돌 선택·백업/복원 및 `quit-pending-save`의 미정산 요청 관측 직후 정상 종료와 최종 bytes/workspace/clean 백업을 검사한다.

배치 비동기 저장: `mise exec -- zig build test-editor-batch-save-async`와
`-Doptimize=ReleaseFast`. `python3 tools/test-editor-batch-save-adversarial.py`는 실제 실패와
정상/복원 대조군을 검사한다. 실제 앱 적용·저장 중 양쪽 도크·완료/Undo는
`python3 tools/editor-project-search-app/run.py --replace-batch --disk-files 2 --count 20 --batch-open-files 32 --batch-save-delay-ms 50 --optimize ReleaseFast`,
재시도는 `--replace-batch-save-retry`로 검사한다. 지연은 격리 사본의 writer에만 주입하며
main 지연과 전체 완료 지연을 구분한다.

네이티브 문서 하나의 비동기 닫기 저장: `mise exec -- zig build test-editor-close-save-async test-editor-close-save-guards`
(Debug/ReleaseFast). `python3 tools/test-editor-close-save-adversarial.py`는 완료·dirty·CAS·수명·대상 세대·후속 저장·pipeline 결함과 정상/복원 대조군을 실행한다.
제품 화면은 `python3 tools/editor-project-search-app/run.py --native-close-save --optimize ReleaseFast --timeout-seconds 120`으로 확인한다.

저장 결과 소비자 수명: `mise exec -- zig build test-editor-save-receipts`와
`-Doptimize=ReleaseFast`. `python3 tools/test-editor-save-receipts-adversarial.py`는 완료 결과의
조기 게시·참조 누락·실패 유실·잘못된 승인·중복 게시 변이를 정상/복원 대조군과 검사한다.
범위와 후속 연결은 [로컬 비동기 저장 계획](plans/editor-local-save-async.md)을 따른다.

원격 재접속 실패·종료: `zig build test-remote-agent-failure-paths`는 제품 AppSession의
연속 EOF 예산·커서·반복 배지 복구와 전체 종료의 할당/소유 자식 회수를 검사한다.
macOS 전용 CI에 포함한다. `zig build test-ssh-reconnect-failure-process`는 실제 CLI를
소유 장애 주입기와 실행해 3회 실패 상한과 backoff 중 SIGINT 취소를 검사한다.
각 gate에 `-Doptimize=ReleaseFast`를 추가할 수 있다. 이는 실물 SSH 서버/PTY 검증과 구분한다.

실제 macOS Terminal Ctrl+C 취소 검증(잠금 해제·손쉬운 사용 필요):
`python3 tools/test-remote-agent-native.py --cli zig-out/bin/maru --terminal-cancel`.
테스트 전용 창을 열므로 실행 중 다른 창으로 포커스를 옮기지 않는다.

원격 앱 재시작 시 과거 기록 재생 경계와 새 이벤트의 정상 동작:
`zig build test-remote-agent-restart-replay` (`-Doptimize=ReleaseFast`도 지원).
소유 loopback SSH·private HOME에서 과거/새 이벤트를 수신해 새 제품 AppSession
프로세스로 배지·알림 예약·턴 캡처를 판정한다. 실제 macOS 앱 창의 종료/재실행과
workspace restore, OS 알림 배너를 검사하는 gate와는 구분한다.

### SSH 출력 할당 실패

`mise exec -- python3 tools/test-ssh-output-oom.py`는 다섯 출력 경로의 할당 실패와 정상 출력·자식 회수를 Debug/ReleaseFast에서 검증한다. 실물 SSH 서버는 사용하지 않는다.

### Save As 순서·취소 기반

`mise exec -- zig build test-editor-save-as-policy`와 `-Doptimize=ReleaseFast`는
OS/I/O 없는 상태 전이를 검사한다. `python3 tools/test-editor-save-as-policy.py`는
격리 사본의 결함 주입과 정상/복원 대조군을 실행한다. 실제 파일 쓰기·UI는 미연결이며
[계획](plans/editor-save-as.md)의 남은 경계를 따른다.

`mise exec -- zig build test-editor-save-as-write test-editor-local-save test-editor-untitled`
(Debug/ReleaseFast)는 새 대상 writer·모델 전환 기반과 기존 쓰기 경로를 검사한다.
`python3 tools/test-editor-save-as-write-adversarial.py`는 격리 사본의 실제 쓰기·전환 결함과 정상/복원 대조군을 대조한다. 제품 UI 연결의 검증은 아니다.

`mise exec -- zig build test-editor-save-as-reservation`(Debug/ReleaseFast)과
`python3 tools/test-editor-save-as-reservation.py`는 문서/목적지 예약·늦은 콜백 신원·
OOM·접수 뒤 취소 판정을 검증한다. NSSavePanel과 실제 저장 진입점 연결은 아래 명령 검사에서 다룬다.

### 이름 있는 문서의 다른 이름으로 저장 연결

`mise exec -- zig build test-editor-save-as-command`와 `-Doptimize=ReleaseFast`는
실제 명령 actor·저장 큐·디스크 경계의 회귀를 실행한다.
`python3 tools/test-editor-save-as-command-adversarial.py`는 격리 사본에서 결함 주입과
정상/복원 대조군을 검사한다.
`python3 tools/editor-project-search-app/build-window-capture.py --output <고정 경로의 새 .app>`으로
캡처 앱을 한 번 만들고 화면 기록 권한을 허용한다. 빌더는 기존 앱을 덮어쓰지 않는다.
`python3 tools/editor-project-search-app/run.py --save-as-command --native-panel-capture-app <같은 .app> --count 3`는 격리 앱에서
실제 NSEvent로 ⌘⇧S를 보내 제품 NSSavePanel의 기본 이름·sheet 연결과 새 경로 저장을
검사한다. 저장 전후는 Metal readback, 실제 저장 창은 ScreenCaptureKit이며 확인은
대상 프로세스의 native sheet를 접근성 API로 조작한다. 별도 타이머로 대화상자 종료와
저장 완료를 기다린 뒤 모델·원본/목적지 bytes를 대조한다. 기본 결과는 홈 캐시에 두며,
명시적 `--output`에도 링크가 없는 저장소 밖의 새 폴더를 사용한다. `/private/tmp`가
패널에서 `/tmp`로 반환되면 기존 부모 링크 거절 계약에 따라 실패한다.
Mac 화면 잠금·검은 캡처는 통과로 취급하지 않는다. 물리 한글 IME 검증은 별도다.
`--save-as-scenario cancel`은 실제 Cancel과 목적지 미생성을,
`--save-as-scenario edit-during-write`는 격리 writer 동기화 뒤 추가 입력·이전 snapshot 저장을
검사한다. 두 옵션은 native 캡처 앱이 필수이며 Undo/Redo도 검사한다.
`--save-as-physical-ime`는 기본 save 시나리오와 native 캡처 앱에서 한국어 CGEvent 조합 중
Save As를 검사한다. 검색용 `--physical-ime`와 함께 쓰지 않는다. 잠금 해제가 필요하며,
현재 실제 실행 완료 여부는 [Save As 계획](plans/editor-save-as.md)을 따른다.

`python3 tools/test-editor-formatter-wait.py`는 격리 저장소에서 EXFB3의 정상·6초 지연·
5초 조기 실패·복원 대조군을 실행한다. 제품 포매터의 20초 timeout은 바꾸지 않는다.

### 자동완성 확정의 Undo 보존

`mise exec -- zig build test-editor-location-request -j2`와 `-Doptimize=ReleaseFast`는
새 메시지 할당 실패 뒤 기존 위치 응답·안내·재시도 예약 정책과 다음 정상 요청을 48조건으로 검사한다.
행동 4개와 초기화 4개(총 8개)이며 [요청 게시 검증](plans/lsp-location-request-publication.md)을 따른다.

`mise exec -- zig build test-editor-location-server -j2`와 `-Doptimize=ReleaseFast`는
네 위치 검색의 실제 서버 종료·재시작, 다른 root 종료, LSP 끄기/켜기를 24조건으로 검사한다.
행동 4개와 초기화 4개(총 8개)이며 [실제 프로세스와 직접 응답의 범위](plans/lsp-location-server-restart.md)를 따른다.

`mise exec -- zig build test-editor-location-retry -j2`와 `-Doptimize=ReleaseFast`는
네 위치 검색의 예약·중복 tick·8회 상한·오류·새 명령·문서 전환을 24조건으로 검사한다.
행동 4개와 초기화 4개(총 8개)이며 [검증 범위](plans/lsp-location-retry-lifecycle.md)를 따른다.

`mise exec -- zig build test-editor-location-result-kind -j2`와 `-Doptimize=ReleaseFast`는
기존 결과와 새 대기의 검색 종류를 64조건으로 대조한다.
행동 4개와 초기화 4개(총 8개)이며 [검증 범위](plans/lsp-location-result-kind.md)를 따른다.

`mise exec -- zig build test-editor-location-picker-save-as -j2`와 `-Doptimize=ReleaseFast`는
실제 Save As와 UTF-8/UTF-16 두 서버의 결과 목록·대기를 64조건으로 대조한다.
행동 5개와 초기화 4개(총 9개)이며 [검증 범위](plans/lsp-location-picker-save-as.md)를 따른다.

`mise exec -- zig build test-editor-code-action-save-as -j2`와 `-Doptimize=ReleaseFast`는
실제 Save As 뒤 코드 액션 목록·메뉴·resolve를 38조건으로 대조하고 이전 경로의
디스크 보존과 새 적용/Undo를 확인한다. 행동 6개와 초기화 4개(총 10개)이며
[검증 범위](plans/lsp-code-action-save-as.md)를 따른다.

`mise exec -- zig build test-editor-tooltip-save-as -j2`와 `-Doptimize=ReleaseFast`는
Save As 전의 호버·시그니처 표시/대기와 취소·충돌·혼합 원본을 26조건으로 대조한다.
행동 5개와 초기화 4개(총 9개)이며 [검증 범위](plans/lsp-tooltip-save-as.md)를 따른다.

`mise exec -- zig build test-editor-completion-shared-history -j2`와 `-Doptimize=ReleaseFast`는
공유 peer와 다른 문서의 다시 읽기·Undo·Redo를 각각 24조건으로 검사한다.
행동 6개와 초기화 4개(총 10개)이며 [검증 범위](plans/lsp-completion-shared-history.md)를 따른다.

`mise exec -- zig build test-editor-completion-history -j2`와 `-Doptimize=ReleaseFast`는
실제 다시 읽기·Undo·Redo 중 이전 자동완성 응답 24조건과 새 확정/Undo를 검사한다.
행동 3개와 초기화 4개(총 7개)이며 [검증 범위](plans/lsp-completion-history-reload.md)를 따른다.

`mise exec -- zig build test-editor-completion-save-as -j2`와 `-Doptimize=ReleaseFast`는
실제 Save As 파일 쓰기/대상 적용, 목록·표시·prefetch·pending Enter, 공유 뷰·취소·worker 충돌,
다른 문서 및 혼합 요청의 보존과 새 확정/Undo를 검사한다. 10개(행동 6개, 초기화 4개)를 강제한다.
[Save As 수명 계획](plans/lsp-completion-save-as.md)의 실제 actor/디스크와 직접 응답 범위를 따른다.

`mise exec -- zig build test-editor-completion-pointer-source -j2`와 `-Doptimize=ReleaseFast`는
실제 제품 frame/overlay 뒤 행 클릭의 원본, 같은 pane/split, 문서 패널/패딩/바깥/잘못된 좌표,
resolve 대기와 정상 확정/Undo를 검사한다. 10개(행동 6개, 초기화 4개)를 강제한다.
[행 클릭 계획](plans/lsp-completion-pointer-source.md)의 controller 증거와 OS/픽셀 한계를 따른다.

`mise exec -- zig build test-editor-completion-focused-source -j2`와 `-Doptimize=ReleaseFast`는
frame 전 focus 변경의 명령/키 원본, 같은 pane와 split, 목록 없는 정상 키 대조와 늦은
resolve·같은 원본 토글/확정/Undo를 검사한다. 9개(행동 5개, 초기화 4개)를 강제한다.
[키 원본 계획](plans/lsp-completion-focused-source.md)에 실제 제품 경로와 미검증 범위를 적는다.

`mise exec -- zig build test-editor-completion-source-switch -j2`와 `-Doptimize=ReleaseFast`는
실제 문서 전환 뒤 새 요청, 동일/다른 primary와 명령/타이핑 트리거, 낡은 결과와 후속 합산,
원본 닫기 및 정상 확정/Undo를 검사한다. 7개(행동 3개, 초기화 4개)를 강제한다.
[원본 전환 계획](plans/lsp-completion-source-switch.md)에 직접 응답과 실제 프로세스의 범위를 적는다.

`mise exec -- zig build test-editor-completion`과 `-Doptimize=ReleaseFast`는
자동완성 제품 판정자 54개와 import 초기화 검사 4개(총 58개)를 실행한다. CMP3는 가득 찬 Undo와
기존 Redo 상태에서 확정 중 할당 실패를 순회해 본문·선택·revision·이력 보존을 검사한다.
실제 OS 입력기 화면 검증은 포함하지 않는다.

### LSP WorkspaceEdit 사전 준비

`mise exec -- zig build test-editor-workspace-edit`와 `-Doptimize=ReleaseFast`는
이름 바꾸기·코드 액션·공유 뷰 제품 회귀와 WEOOM1 실패 주입을 실행한다(총 21개).
단일/여러 열린 문서·닫힌 파일 혼합, Undo/Redo·선택·revision 보존, 동일 본문 편집,
선택 없는 뷰, 이력 ID 고갈, 공유 정본의 작업 되돌리기를 검사한다.
물리 IME·실제 메모리 고갈·전원 손실의 검증을 대신하지 않는다.

### 백업 복원 실패 시 본문·Undo 보존

`mise exec -- zig build test-editor-backup-restore`와 `-Doptimize=ReleaseFast`는
U4b/U4c/U4d 제품 회귀·백업 reader·복구 저장소와 U4b-19 실패 주입을 실행한다(초기화 검사 포함 총 40개).
로컬 ID·기존 untitled의 선택 유무, Undo/Redo·공유 뷰 보존, 이력 ID 고갈·읽기 전용 거절,
원본 백업 바이트와 정상 복원의 Undo를 검사한다. `test-editor-recovery-codec`와
`test-editor-recovery-window`는 복구 포맷과 창 staging 회귀를 함께 확인한다.
물리 IME·실제 전원 손실·OS 전체 메모리 고갈은 별도 검증이다.

### 이름 없는 문서 첫 저장의 응답 지연 실측

`python3 tools/measure-editor-untitled-save.py`는 격리 실제 앱을 빌드하고 64KiB/1MiB 문서의
첫 저장을 무지연/200ms 주입 각각 세 번 실행한다. `--app <같은 하네스의 앱>`으로 빌드를
재사용할 수 있다. `--output <저장소 밖 새 폴더>`에 원본 manifest 경로와 집계를 남긴다.
하위 실행은 `tools/editor-project-search-app/run.py --untitled-save-benchmark
--untitled-bytes 65536 --untitled-delay-ms 200`이다. 제품 코드에 지연을 넣지 않는다.
측정의 의미·범위와 후속 연결안은 [첫 저장 비동기 전환](plans/editor-untitled-save-async.md)을 따른다.

첫 저장 실측의 판정 반례는 `python3 tools/test-editor-untitled-measurement.py`,
판정 보호 결함 주입은 `python3 tools/test-editor-untitled-measurement-adversarial.py`로 검사한다.
집계 도구의 `--optimize Debug|ReleaseFast`는 실제 앱의 빌드 모드와 대조한다. 중복 크기와
바이너리·주입 소스·하네스가 섞인 표본군은 거절한다.


### 이름 없는 로컬 문서의 비동기 첫 저장 회귀

`mise exec -- zig build test-editor-first-save-async test-editor-untitled -j2`는
worker를 차단한 채 저장 중 입력·닫기·외부 생성·예약·workspace 이동을 재현한다.
`python3 tools/test-editor-first-save-async-adversarial.py`는 격리 사본에 완료 신원·
saved 기준·entry 게시·반복 저장·닫기 대상·배타 생성 결함을 주입해 판정자를 대조한다.
정상 사본과 중복 보호 하나만 바꾼 대조군도 실행한다. 제품 checkout은 변경하지 않는다.

### 명령 팔레트의 동적 IME 문맥

`mise exec -- zig build test-inline-text-input test-inline-text-input-owned`는 고정 문맥의 기존
9개와 동적 저장·깊은 snapshot·할당 실패·긴 입력의 14개 판정자를 Debug·ReleaseFast에서 실행한다.
`mise exec -- zig build test-palette-ime-context`는 실제 AppSession의 긴 검색어, 한자 preview,
잘못된 범위 뒤 key 전체 rollback, snapshot OOM 뒤 재시도, 닫기/재열기의 stale owner 거절을 확인한다.
후자는 `-Doptimize=ReleaseFast`로도 실행한다. 실제 OS 후보창·픽셀 검증을 대체하지 않는다.
계약과 실제 재현 기록은 [명령 팔레트 IME 문맥](plans/command-palette-ime.md)을 따른다.


### 첫 저장 완료 대기와 이벤트 통지 비교

`tools/probe-editor-first-save-completion.py --source <첫 저장 하네스의 준비 source> --output <저장소 밖 새 경로>`는 별도 사본의 Debug 앱 하나로 tick/event 각각 12표본을 검사한다. 실제 파일·모델 완료 관측이며 첫 paint 시각은 포함하지 않는다. `python3 tools/test-editor-first-save-completion.py`는 phase 판정과 사본 경계의 반례를 검사한다. 준비·실행 명령과 한계는 [완료 통지 계획](plans/editor-first-save-completion-wake.md)을 따른다.

### 로컬 저장 완료 통지

`mise exec -- zig build test-editor-save-wake`와 `-Doptimize=ReleaseFast`는 frame tick 없이 저장 접수·완료·입력 재개와 늦은 알림을 검사한다. `python3 tools/test-editor-save-wake-native.py`는 실제 main run loop와 worker join을, `python3 tools/test-editor-save-wake-adversarial.py`는 통지 누락/재예약 유실과 정상·복원 대조군을 검사한다. 범위와 한계는 [저장 이벤트 계획](plans/editor-save-event-wake.md)을 따른다.


### 저장 통지의 여러 창·연속 요청·재진입 추가 검증

`python3 tools/test-editor-save-wake-extra.py`는 격리 사본에서 다섯 추가 시나리오를 Debug/ReleaseFast로 실행한다. 여러 창의 첫 저장·32개 연속 접수·한 창의 IME 닫기 대기 중 다른 창 진행·실패 후 재저장·중첩 drain 방어를 검사하고, 대응 결함 다섯 개와 정상/복원 대조군을 확인한다. 재진입 호출 훅은 사본에만 넣으며 제품 공개 API나 원본 파일을 바꾸지 않는다. 실제 OS의 중첩 이벤트나 물리 IME 입력 재현과는 구분한다.

## 편집기 미저장 백업 호출 비용

`python3 tools/probe-editor-backup.py --adversarial`는 별도 소스 사본의 제품 백업 tick을
ReleaseFast로 실행한다. 64KiB·1MiB·8MiB의 이름 없는/로컬 ID 문서에 대해 최초·반복 기록과 삭제를
측정하고, 기존 백업 계약 13개와 다섯 의미 결함 주입·원복 대조군을 확인한다.
`python3 tools/test-editor-backup-probe.py`는 표본 누락·중복·내용 검증과 구간 귀속 판정을 검사한다.
산출물과 해석 한계는 [백업 실측 계획](plans/editor-backup-main-latency.md)을 따른다.
실제 AppKit 입력·렌더 프레임 지연이나 cold-cache 성능을 뜻하지 않는다.

## Elements 계층 탐색 검증

앱 번들을 순차 빌드한 뒤 실행한다(동시에 번들 packager를 실행하지 않는다).

```sh
mise exec -- zig build test-inspector test-chrome-ui -j2
mise exec -- zig build macos-app-bundle -j2
python3 tools/inspector-tree-app/run.py --app zig-out/Maru.app/Contents/MacOS/maru-macos-app --output /tmp/maru-tree-새경로 --rounds 20
python3 tools/inspector-tree-app/verify.py /tmp/maru-tree-새경로
python3 -m unittest discover -s tools/inspector-tree-app -p 'test_*.py'
python3 tools/test-inspector-picker-adversarial.py
```

실제 파일·SCM·세션 도크, 다섯 Inspector 배치, 한·영·2×·Paused 상태를 포함한다.
Elements 트리는 사이드바 머리·사이드바·탭 줄·도크 머리를 도크 트리보다 먼저 싣고 위·아래 배치 패널은 두어 줄만 보이므로,
회차마다 같은 fixture 를 한 번 먼저 띄워(`probe-*`) 앞선 뿌리와 보이는 줄 수를 재고 트리 모양이 가라앉기를 기다린 뒤,
본 실행에서 그 뿌리를 접고 Down 으로 스크롤해 도크 뿌리를 다룬다(`probe-plan.json`).
결과에는 회차별 가설·CLI 표본·native event report·Metal PNG와 바이너리 SHA256이 있다.
NSEvent/Metal 검증이며 물리 HID·WindowServer 화면·실제 OS IME 증거와 구분한다.
조회 계약은 [UI 요소 계획](plans/ui-inspector.md)을 따른다.


### Inspector 사이드바 초기화 회귀

`mise exec -- zig build test-inspector-sidebar-regressions -j2`는 native resize 전 입력과
published picker, sidebar 클릭·닫기·reorder·그룹 drop, editor workspace capture OOM의
**14개** focused 판정을 실행한다. `-Doptimize=ReleaseFast`도 지원한다.
전체 macOS app-host-abi/CI 검증을 대체하지 않는다.

### 여러 문서 닫기의 현재 계약 검증

```sh
mise exec -- zig build test-editor-multi-close-contract
mise exec -- zig build test-editor-multi-close-contract -Doptimize=ReleaseFast
```

실제 탭 닫기 진입점의 경고·취소·버리기·포커스 무효화와 두 파일의 원본 bytes를 검사한다.
현재 다중 문서 확인창은 저장 명령이 아니다. 로그의 호출 시간은 헤드리스 진단값이며,
AppKit 응답 지연이나 다중 파일 저장 성능의 실측값이 아니다. 상세 범위는
[로컬 저장 계획](plans/editor-local-save-async.md#여러-문서-닫기-진입점-검증-2026-10-22)을 따른다.

### SSH 자식 FD 격리

`mise exec -- python3 tools/test-ssh-fd-isolation.py`: 일곱 SSH 실행 경로의 다섯 FD/stdio 공격 조건과 정상 대조군을 Debug/ReleaseFast에서 검사한다. 실물 SSH 서버는 필요하지 않다.

### 호스트 언어 서버와 편집기 테스트 격리

```sh
mise exec -- zig build test-editor-host-discovery-isolation -j2
mise exec -- zig build test-editor-host-discovery-isolation -Doptimize=ReleaseFast -j2
python3 tools/test-editor-host-discovery-isolation.py
```

첫 두 명령은 기존 실패 9개와 탐색 설정의 중첩 원복·override 대조군을 실행한다(행동 검사
10개와 초기화 5개). LSP가 검사 대상이 아닌 키 입력·공유 찾기·늦은 응답 검사는 LSP를 끈다.
LSPE2는 빈 서버 override로 서버 부재를 명시하고, LSPE19는 기존 도구 환경의 최소 PATH와
저장소 훅이 추가한 서버를 사용한다. LSPE19의 Homebrew 등
관례 위치 탐색 제한은 테스트 전용이며 이전 값을 원복한다. 제품의 PATH·관례 위치 탐색과
신뢰 확인 동작은 바꾸지 않는다.

마지막 명령은 격리 사본에 독립 Git 저장소를 만들고 실행 가능한 가짜 `zls`를 PATH 맨 앞에 둔 뒤 정상 대조군,
격리 조건을 하나씩 제거한 결함 10개, 원복 대조군을 실행한다. 각 결함은 대상 테스트의
실제 단언 실패로 판정하며 컴파일·선택 개수 오류를 검출 성공으로 세지 않는다. 신뢰 전에
가짜 서버가 실행되면 실패한다. 결과와 소스 신원은 출력된 임시 경로에 보존한다.

로컬 Homebrew에 `zls`가 있는 기기에서 기존 9개 실패가 재현됐고, 당시 CI 로그에서는
같은 테스트가 실제 실행돼 통과했다. 원인은 설치된 서버가 발견돼 테스트 도중 신뢰 확인창이
열린 것이었다. 이 차이를 키 입력이나 IME 제품 결함으로 단정하지 않는다.
## Inspector 사이드바 상단 도구 검증

`mise exec -- zig build test-inspector test-inspector-header-regressions test-inspector-sidebar-regressions macos-app-build -j2`로
발행·배지/창 드래그·기존 카드 입력과 실제 앱을 준비한다. 빌드가 끝난 전체 bundle을 새 경로에 복사한 뒤
`python3 tools/inspector-picker-app/run.py --app <고정 앱>/Contents/MacOS/maru-macos-app --output <새 경로> --sidebar-header --rounds 20`과
`python3 tools/inspector-picker-app/verify_sidebar_header.py <같은 경로>`로 실제 callback·CLI·Metal 증거를 대조한다.
`python3 tools/test-sidebar-header-adversarial.py`는 컴파일한 결함의 거부와 정상/동등/복원 대조군을 검사한다.

## Inspector 사이드바 하위 세션 검증

`mise exec -- zig build test-inspector test-chrome-ui test-inspector-sidebar-regressions macos-app-build -j3`로
중립 행·실제 host 입력·보관 목록 갱신과 앱을 검증한다. 빌드가 끝난 bundle을 새 경로에 고정한 뒤
`python3 tools/inspector-picker-app/run.py --app <고정 앱>/Contents/MacOS/maru-macos-app --sidebar-sessions --rounds 20 --output <새 경로>`와
`python3 tools/inspector-picker-app/verify_sidebar_sessions.py <같은 경로>`를 실행한다.
`python3 tools/test-sidebar-close-adversarial.py`는 격리 소스에서 컴파일한 결함과 정상/동등/복원 대조군을 검사한다.

## Inspector 사이드바 세션 닫기 검증

`mise exec -- zig build test-inspector test-chrome-ui test-inspector-sidebar-regressions macos-app-build -j3`로
발행·실제 glyph 위치·일반 입력·닫기 확인 경로와 앱을 검사한다. 빌드가 끝난 전체 bundle을 고정한 뒤
`python3 tools/inspector-picker-app/run.py --app <고정 앱>/Contents/MacOS/maru-macos-app --sidebar-close --rounds 20 --output <새 경로>`와
`python3 tools/inspector-picker-app/verify_sidebar_close.py <같은 경로>`를 실행한다.
`python3 tools/test-sidebar-close-adversarial.py`는 컴파일한 결함 13종과 정상/등가/복원 대조군을 검사한다.


### Formatter/LSP descriptor isolation

`mise exec -- zig build test-editor-process-isolation`과 같은 명령의 `-Doptimize=ReleaseFast`는 formatter 기본 동작·시한·상한 및 sibling exec의 descriptor 누수 회귀를 실행한다. 7 tests/7 passed를 요구하며 macOS-only CI도 같은 고리를 실행한다. LSPB15의 그룹·cwd 회귀와 EFP4의 준비 시한을 포함한다. 전체 출하 체제 회귀는 `mise exec -- zig build test-editor -Doptimize=ReleaseFast`다. 강제로 끼운 exec에서 sibling 생존 중 EOF·정확한 출력까지 확인하며 실행 횟수만 세지 않는다.

### 편집 뒤 프레임 작업량 관측

`mise exec -- zig build test-editor-edit-cost -j2`로 큰 Zig/Swift 문서의 프레임 작업량과
카운터 경계 조건을 검사한다. `-Doptimize=ReleaseFast`를 추가해 최적화 빌드에서도 실행한다.
실행 범위와 실제 AppKit 검증과의 구분은 [편집 비용 계획](plans/editor-edit-frame-cost.md#ew0-후속-검증)을 따른다.


### 검색 워커 fd 격리

`mise exec -- zig build test-editor-search-fd-isolation`과 `-Doptimize=ReleaseFast`는 20개 서로 다른 실제 제품 runner 시나리오를 실행하며 macOS에서 20 compiled/20 passed를 요구한다. fd 격리·부모 소유권·cwd/env/argv·입출력·취소·시한·오류 회수·준비/stream OOM을 검사한다. macOS-only CI와 `test-editor`에도 연결된다. 번들 rg 회귀는 `test-macos-project-search-worker test-macos-project-search-roots test-macos-project-search-adapter`다. 보호 API gate는 `tests/boundary/spawn_cloexec_axis.zig`이며 Zig 0.17 Darwin의 표준 spawn도 검사한다.

### SSH 업로드 파이프 실패 정리

`mise exec -- python3 tools/test-ssh-pipe-cleanup.py`: macOS 실제 FD 고갈 다섯 시나리오와 정상 명령 대조군을 Debug/ReleaseFast에서 실행한다. 범위는 [SSH 통합](ssh-integration.md#ssh-업로드-파이프-생성-실패의-소유권)을 따른다.

### SSH 자식 회수의 신호 중단

`mise exec -- python3 tools/test-ssh-wait-retry.py`는 실제 자식 대기에 단발/반복 신호를 보내 종료 코드와 ECHILD를 확인한다(Debug/ReleaseFast 각 6개).

### 고정 헤더의 화면 주변 탐색

`mise exec -- zig build test-editor-sticky-ancestors -j2`와 `-Doptimize=ReleaseFast`로
심볼 후보·전체 집계·기존 STK·할당 실패·C 트리 수명을 확인한다.
`python3 tools/editor-sticky-ancestors-app/run.py --output <빈 외부 경로>`는 격리 앱의
과거 긴 랩 본문과 현재 중첩 함수 화면을 Metal PNG로 남긴다.
범위와 한계는 [EW1 계획](plans/editor-edit-frame-cost.md#ew1-구현과-검증)을 따른다.


### 접힘 계산 방식 비교 실측(EW2)

과거 프로토타입의 재현은 제품 연결 전 커밋 `7d7b3357d`에서 실행한다.
현재 제품 소스의 비교는 아래 `editor-fold-product`를 사용한다.

제품 적용 전의 독립 사본 비교다. 의존성을 준비한 뒤
`python3 tools/editor-fold-measure/run.py --output <새 외부 경로> --deps "$PWD/zig-pkg"`로
기준·증분·지연을 빌드하고 고정 원문·원시 입력 시간·캐시 저장소·RSS를 기록한다.
정확성 패스는 `--resume --run-only --verify-each-edit 1 --prefix verify --repetitions 1`,
성능 패스는 `--resume --run-only --verify-each-edit 0`으로 분리해 실행한다.
`python3 tools/editor-fold-measure/summarize.py <출력>`으로 행렬을 집계하고,
`python3 tools/editor-fold-measure/review.py <출력>`은 별도 사본에 실패를 주입한다.
실제 AppKit 경로는 같은 디렉터리의 `gui.py`가 격리 앱을 빌드한다.
범위·한계·기록 파일은 [비교 실측](plans/editor-fold-cost-measurement.md)을 따른다.

### 제품 증분 접힘(EW2)

`mise exec -- zig build test-editor-fold-cache test-editor-incremental-folds -j2`는 캐시와 전체 순회,
할당 실패·재시도·공유 뷰·Undo/Redo·LSP 우선권·파싱 재개를 검사한다.
`python3 tools/editor-fold-product/run.py --output <새 외부 경로> --deps "$PWD/zig-pkg"`는
제품 소스의 전체 순회/캐시 호출을 비교한다. `--fixtures <기존 fixtures>`로 고정 원문을 재사용한다.
실패 주입은 같은 디렉터리의 `review.py`로 별도 사본에서 수행한다.
제품 GUI는 `tools/editor-fold-measure/gui.py`의 `--product --modes 0,1 --foreground`로 관측한다.
정확성/성능 분리와 상세 명령은 [제품 EW2](plans/editor-incremental-folds.md)를 따른다.


### 주소창 IME 범위 문맥

- `mise exec -- zig build test-address-field-ime -j2`: 주소창의 기존 편집·NFD 회귀와 새 UTF-16 범위·owner 검사를 함께 실행한다.
- `mise exec -- zig test src/chrome.zig --test-filter 'address IME'`: OS 없는 TextField IME 모델 검사. `-O ReleaseFast`도 실행한다.
- 실제 후보창 검증은 [주소창 IME 계획](plans/address-field-ime.md)의 별도 GUI 증거다. 위 단위 검사만으로 실제 후보창 성공을 주장하지 않는다.

- `python3 tools/address-ime/run.py --output <새 저장소 밖 경로>`: 외부 사본을 준비·빌드한 후 실제 중간 선택 대체와 후보창 5회 PNG/OCR을 검사한다. `--prepare-only`와 `--app <고정 실행 파일>`을 지원한다.
- `--mode diagnostic`은 PNG 없이 입력 진단만 수행하며 `full_validation=false`다. 전체 검증 성공으로 인정하지 않는다.

### 주소창 실제 포인터 workflow

- `python3 tools/address-ime/pointer.py --output <새 외부 경로>`: 클릭·드래그/Shift+Right 선택과 다른 pane 클릭 복귀를 실제 CGEvent로 확인한다. `--prepare-only`, `--app`, `--mode diagnostic`은 기존 주소창 도구와 같다.
- `python3 -m unittest discover -s tools/palette-ime -p 'test_*.py'`: 순수 포인터 admission은 macOS에서 Swift로 컴파일하며 실제 이벤트는 전송하지 않는다.
- `python3 -m unittest discover -s tools/address-ime -p 'test_*.py'`: fixture 위장·잘못된 선택과 focus·receipt 재사용을 거부한다.
- 현재 실제 입력의 대기 상태와 범위는 [포인터 workflow 계획](plans/address-field-ime-pointer.md)을 따른다.


### 괄호 구조 동일성 재사용

`mise exec -- zig build test-editor-bracket-reposition -j2`와 `-Doptimize=ReleaseFast`는
중립 33개(행동 5개)·제품 7개(행동 3개)의 선택/성공 수를 강제한다.
전체 판정 기준과 색·짝·탐색, 현재 긴 줄 제외와 설정 변경, 늦은 불일치의 원자성,
공유 뷰 입력·Undo/Redo 및 실제 resolver 호출 감소를 검사한다.
격리 결함 주입과 짝지은 제품 frame 비교는 [계획](plans/editor-bracket-shape-reuse.md)을 따른다.
전체 실측 분포·원시 자료·독립 검증 명령은 [비교 결과](../tools/editor-bracket-reposition/results.md)에 있다.
물리 IME·Metal 픽셀·GPU present 증거를 대신하지 않는다.

## 이름 변경·다른 이름으로 저장 IME

- `mise exec -- zig build test-inline-rename-ime test-address-field-ime test-editor-untitled -j2`: NFD 보존·UTF-16 범위·세대 전환·후보 Return·기존 저장 경로를 검사한다.
- `python3 -m unittest discover -s tools/rename-ime -p 'test_*.py'`: 이름 조기 확정·이전 owner·화면/콜백 기록 손상을 거절하는 독립 검증기 대조군이다.
- `python3 tools/rename-ime/run.py --output <새 외부 경로> --mode diagnostic`: 사본 앱을 빌드하고 실제 키 입력·후보 취소/선택·별도 Return 이름 확정·터미널 복귀를 확인한다. 화면 픽셀 통과를 뜻하지 않는다.
- 같은 앱에 `--app <고정 실행 파일> --mode live`를 쓰면 서로 다른 후보창 5개와 PNG/OCR을 추가 검사한다. workspace 이름 변경 장면이며 Save As 파일 생성 GUI를 대신하지 않는다.

### LSP 심볼 이름 변경 IME GUI

- `mise exec -- zig build test-symbol-rename-ime-oracles test-editor-workspace-edit test-inline-rename-ime -j2`: 독립 증거 검사기와 기존 WorkspaceEdit/공용 rename 회귀를 확인한다.
- `python3 tools/symbol-rename-ime/run.py --output <새 외부 경로> --case hanja`: 실제 후보 입력 뒤 별도 Enter에서만 rename 요청을 보내는지, 두 파일 적용·저장·Workspace Undo를 검증한다. `korean`, `cancel`, `server-error`, `stale`도 별도 실행한다.
- `--app <고정 사본 실행 파일>`로 앱을 재사용한다. 서버는 기존 제어용 fake LSP 프로세스이며 실제 SDK 검증으로 주장하지 않는다. 격리·wire·독립 재검증과 한계는 [도구](../tools/symbol-rename-ime/README.md)와 [계획](plans/symbol-rename-ime-gui.md)을 따른다.

실제 서버는 같은 명령에 `--clangd /absolute/path/to/clangd`를 명시해 opt-in한다. 자동 설치 없이
`hanja`·`korean`·`cancel`·`stale`를 지원하며 제어 서버 증거와 구분한다.
같은 줄의 한글·이모지 앞 위치 검증은 `--unicode-prefix`를 더하며 새 prefix-aware 사본 앱을 사용한다.

### 파일 탐색기 이름 변경 IME GUI

- `mise exec -- zig build test-file-tree-model test-file-tree-rename-ime-oracles -j2`: 로딩 중 선택 신원 보존·실제 부재/접힘 fallback·사용자 선택 유지와 독립 파일 증거 검사기를 확인한다.
- `python3 tools/file-tree-rename-ime/run.py --output <새 외부 경로> --case hanja`: 사본 앱에서 실제 한자 후보 취소/선택·별도 Enter rename·새 트리 선택·원본 bytes/inode를 확인한다. `korean`, `cancel`, `collision`, `write-failure`도 각각 실행한다.
- `--app <고정 사본 실행 파일>` 재사용, 화면 캡처·복사본 identity 판정과 한계는 [도구 설명](../tools/file-tree-rename-ime/README.md)과 [계획](plans/file-tree-rename-ime-gui.md)을 따른다.

### 이름 없는 문서 첫 저장 IME GUI

- `mise exec -- zig build test-untitled-save-ime-oracles test-editor-first-save-async test-editor-untitled test-inline-rename-ime -j2`: 독립 증거 검사기와 기존 첫 저장·공용 rename 입력 회귀를 검사한다.
- `python3 tools/untitled-save-ime/run.py --output <새 외부 경로> --case hanja`: 사본 앱으로 후보 선택 Return·별도 저장 Return과 실제 한자 파일 생성을 검증한다. `korean`, `cancel`, `overwrite`, `reject`, `write-failure`도 각각 별도 실행한다.
- `--app <고정 사본 실행 파일>`로 같은 앱을 재사용한다. 기존 화면 캡처 앱·사유 쓰기 실패 폴더·증거와 한계는 [도구 명령](../tools/untitled-save-ime/README.md)과 [계획](plans/untitled-first-save-ime-gui.md)을 따른다.

### Save As 파일명·파일 생성 GUI

- `mise exec -- zig build test-save-as-gui-oracles -j2`: 파일·모델·native action·캡처 기록을 독립 대조하는 검사기의 정상/손상 대조군이다. 실제 GUI를 실행하지 않는다.
- `python3 tools/editor-project-search-app/run.py --save-as-command --save-as-only --native-panel-capture-app "/Users/yoonhb/Applications/Maru Screen Capture.app" --output <새 외부 경로>`: 사본 앱으로 이름 있는 문서의 native 저장 대화상자와 실제 파일 생성을 확인한다. 캡처 앱은 별도로 빌드·화면 기록 허용된 앱을 지정한다.
- `--app <이 하네스로 빌드한 실행 파일>`로 같은 앱을 재사용한다. `--save-as-name 한.txt --save-as-filename-input korean` 또는 `--save-as-name 韓.txt --save-as-filename-input hanja`는 실제 두벌식 키 입력과 한자 확정을 확인한다. ASCII 확장자는 AX로 붙이며 Save As 단축키는 AppKit 이벤트다.
- `--save-as-existing-target`은 기존 목적지에 sentinel을 만들고 Replace 확인을 수락한다. `--save-as-overwrite-choice cancel`은 Replace를 거부한 뒤 저장 대화상자도 취소한다. `--save-as-scenario cancel`은 곧바로 저장 대화상자를 취소한다.
- 원본 bytes·목적지 bytes·문서 경로·dirty·pending·Undo/Redo를 각각 확인한다. `--save-as-only`는 프로젝트 검색 장면을 실행하지 않으며 검색 성능 수치를 만들지 않는다. 상세 범위와 한계는 [계획](plans/save-as-file-lifecycle-gui.md)을 따른다.

### 시맨틱 토큰 서버 호환성

`mise exec -- zig build test-editor-semantic-recovery -j2`는 EOF·UTF-8/UTF-16 범위, gopls 활성화 옵션, 응답 유실·늦은 seq·refresh를 검사한다. 중립 31개(행동 3개)와 macOS 제품 7개(SMT 행동 3개)를 강제한다. `tools/editor-theme-gallery/run_lsp.py`의 실제 서버 캡처로 색 결과를 별도로 확인한다.

## 설정 검색창 IME

- `mise exec -- zig build test-settings-search-ime test-inline-text-input test-inline-text-input-owned test-address-field-ime test-inline-rename-ime -j2`: 64/32바이트 고정 용량, NFD·중간 재변환·후보 Enter·설정 owner 전환·필터 할당 실패 및 기존 입력창 회귀.
- `python3 -m unittest discover -s tools/settings-ime -p 'test_*.py'`: 합성 정상 대조군과 독립 손상 기록 거절. 실제 GUI 성공을 뜻하지 않는다.
- `python3 tools/settings-ime/run.py --output <새 외부 경로> --mode diagnostic`: 사본 앱을 준비·빌드한 뒤 실제 두벌식·후보 취소/선택·설정 종료·터미널 복귀를 확인한다.
- 같은 고정 앱의 `--app <실행 파일> --mode live`는 서로 다른 후보창 5개와 독립 PNG/OCR을 추가 검사한다. 실제 입력과 pixel 결과는 [계획](plans/settings-search-ime.md)에 구분해 기록한다.

### 프로젝트 검색 첫 Tab 전달 진단

실제 post 완료와 앱 수신·처리·필드 이동을 대조하는 짧은 private GUI 명령은
[진단 계획](plans/project-search-tab-delivery.md)을 따른다. `tab_probe.py` 성공은 전체 후보창
PNG/OCR 검증과 구분한다. 독립 검사기 대조군은 다음 명령으로 실행한다.

```sh
python3 -m unittest discover -s tools/project-search-ime -p 'test_*.py'
```

### 실제 SDK LSP 편집 회귀 (선택 실행)

`mise exec -- zig build test-editor-real-lsp-oracles`는 SDK 없이 91개 Python 증거/소유권 시험 함수를 실행한다.
기본 `zig build test`에도 포함한다. 실물 SDK 실행은 opt-in이다:

```sh
python3 tools/editor-lsp-real/run.py --build --optimize Debug \
  --servers-json /absolute/path/servers.json \
  --output "$HOME/.cache/maru-agent-artifacts/lsp-real-debug-unique"
# ReleaseFast도 별도의 새 output으로 실행한다.
python3 tools/editor-lsp-real/verify.py /absolute/path/saved-output
```

Rust·Go·Kotlin·Dart·Scala의 실제 서버와 AppSession으로 진단 발생/해소, 호버, 같은 파일 정의 이동/복귀,
완성 적용/Undo를 검사한다. SDK 자동 설치와 GUI 입력 검증은 포함하지 않는다.
설정·증거 형식·버전 없는 진단의 한계는 [실행 안내](../tools/editor-lsp-real/README.md)가 소유한다.


### 실제 SDK 저장 시 포맷

`python3 tools/editor-lsp-real/run.py --scenario format-save --build --optimize Debug --servers-json /absolute/path/servers.json --output /absolute/new/output`은 Rust·Go의 ⌘S 포맷·저장·Undo와 stale/시한 뒤 저장·설정 끔을 검사한다.
`--optimize ReleaseFast`도 새 출력으로 실행한다. 원본 wire의 시간·저장 순서와 클라이언트 처리 지연의 한계는 [저장 시 포맷 회귀 계약](../tools/editor-lsp-real/format-save.md)을 따른다.

### 실제 SDK 다중 파일 이름 바꾸기

`python3 tools/editor-lsp-real/run.py --scenario rename --build --optimize Debug --servers-json /absolute/path/servers.json --output /absolute/new/output`은 Rust·Go의 열린/닫힌 파일 rename·저장·Undo Rename과 stale/읽기 실패 거절을 확인한다.
`--optimize ReleaseFast`도 새 출력으로 실행한다. 실행·응답 처리 시점 제어와 한계는 [실제 rename 계약](../tools/editor-lsp-real/rename.md)을 따른다.

### 실제 SDK 다중 파일 회귀

`python3 tools/editor-lsp-real/run.py --scenario multi-file --build --optimize Debug --servers-json /absolute/path/servers.json --output /absolute/new/output`은 Rust·Go의 다른 파일 정의/복귀·열린 문서 의존 진단·자동 import와 Undo를 검사한다.
`--optimize ReleaseFast`도 새 출력으로 실행한다. 기존 단일 모드와 SDK 없는 기본 검사는 유지한다.
상세 실행·컴파일 지문·서버 내부 분석 version의 한계는 [다중 파일 계약](../tools/editor-lsp-real/multi-file.md)을 따른다.


### Rust 진단 pull 복구

`mise exec -- zig build test-editor-rust-pull -j2`와 `-Doptimize=ReleaseFast`는
취소 응답 해석·L2 backoff·Rust 서버 선택과 실제 AppSession의 pull/refresh/늦은 push 거부를 검사한다.
31개 순수 테스트(모듈 참조 포함)와 12개 제품 테스트(모듈 참조 포함)가 각각 전부 통과해야 한다.
SDK 없는 Python 증거 검사는 `test-editor-real-lsp-oracles`(현재 91개 시험 함수)다.
실제 SDK 검증은 [실행 안내](../tools/editor-lsp-real/README.md)의 명시적 opt-in 명령을 쓴다.

### 사이드바 검색창 IME

`zig build test-sidebar-search-ime`는 native owner·범위 편집·실패 복구와 중립 표시 모델을 검사한다.
실제 두벌식·한자 후보창 검증과 권한·외부 증거 절차는 [구현 계획](plans/sidebar-search-ime.md)을 따른다.

## 실제 LSP judge의 정의 재시도 알림 회귀

`mise exec -- zig build test-editor-real-lsp-retry -Doptimize=Debug`와 `-Doptimize=ReleaseFast`는
초기 정의 null의 알림을 실제 키 경로로 확인한 뒤 자동완성 표시·Enter·Undo를 검사한다.
20개 카운터/알림/입력 소유 상태 대조를 포함한 제품 회귀 2개 + 모듈 참조 4개이며 SDK는
필요 없다. macOS-only 게이트와 기본 macOS 제품 테스트에 포함한다.
[원인과 관측 계약](../tools/editor-lsp-real/completion-retry.md)이 상세 범위를 소유한다.

### SCM 커밋 메시지 native IME

`mise exec -- zig build test-scm-commit-ime -j2`는 커밋 메시지 UTF-16 범위, LF/TAB·NFD 보존과
금지 문자 제거, 저장소별 초안, 후보 Return 소비, 실패 시 텍스트·스크롤 복구를 검사한다.
기존 저장소별 복원·첫 읽기 지연·비운 초안 회귀도 포함하며 host/discovery 합계는 39개다.
중립 위생·표시 모델은 Debug와 ReleaseFast로 실행한다. 실제 OS 후보창과 PNG/OCR은 별도 검증이다.

`python3 -m unittest discover -s tools/scm-commit-ime -p 'test_*.py'`는 독립 판정기의 정상·손상 기록을 검사한다.
`python3 tools/scm-commit-ime/run.py --output /private/tmp/maru-scm-ime-<고유명> --mode diagnostic`는
격리 Git 저장소에서 실제 입력·후보창 geometry를 확인하며 픽셀 성공을 주장하지 않는다. 같은 최종 앱으로
`--mode live --app <앱 실행 파일> --output <새 외부 경로>`를 실행해야 PNG/OCR 검증이 완료된다.

## Inspector 검색창 native IME

`mise exec -- zig build test-inspector-search-ime test-inspector test-settings-search-ime test-scm-commit-ime -j2`는
범위 편집·고정 용량·조합 취소·owner 전환·별도 창 focus·기존 Inspector 키와 공용 설정/SCM 회귀를 확인한다.
중립 모델은 Debug/ReleaseFast 각각 실행한다.
`python3 -m unittest discover -s tools/inspector-ime -p 'test_*.py'`는 독립 판정기의 정상·손상 대조군이다.
실제 검증은 `python3 tools/inspector-ime/run.py --scene attached --mode diagnostic --output <새 외부 경로>`로
시작한다. 같은 고정 앱에 `--app <실행 파일>`을 주고 `--scene detached`를 별도로 실행한다.
`--mode live`만 독립 후보창 PNG/OCR을 검사하며 진단 결과를 픽셀 성공으로 해석하지 않는다.

심볼 피커 IME: `mise exec -- zig build test-symbol-picker-ime -j2`는 실제 editor fixture에서
UTF-16 범위·owner 전환·후보 Return·모든 키 할당 실패의 입력/목록 보존을 검사한다.
`python3 tools/symbol-picker-ime/mutations.py --output <new-external-dir>`는 제품 변이를 격리 사본에서 검사한다.
`python3 tools/symbol-preview-app/run.py --output <new-external-dir>`는 실제 AppKit 콜백과 Metal 화면 회귀이며
물리적 한국어 HID·OS 후보창 증거는 아니다.

심볼 피커 실제 입력/후보창: `python3 tools/symbol-picker-ime/run.py --output <new-external-dir>`.
`--mode diagnostic`은 실제 HID·문서/이동 상태만 검사하며 PNG/OCR 완료로 계산하지 않는다.
`--app <fixed-app>/Contents/MacOS/maru-macos-app`으로 권한을 허용한 고정 앱을 재사용한다.

참조 결과 피커 IME: `mise exec -- zig build test-reference-picker-ime -j2`는 범위·결과 owner·OOM과 독립 기록 손상 검사를 실행한다.
제품 변이는 `python3 tools/reference-picker-ime/mutations.py --output <new-external-dir>`로 격리 검증한다.
실제 입력/후보창은 `python3 tools/reference-picker-ime/run.py --output <new-external-dir>`를 쓰고,
`--mode diagnostic`은 PNG/OCR 통과로 계산하지 않는다. `--app <fixed-app>/Contents/MacOS/maru-macos-app`으로 앱을 고정한다.


복구 목록 검색 IME: `mise exec -- zig build test-recovery-picker-ime -j2`는 범위·세대·목록 갱신·OOM과
실제 private 백업의 후보 Return/별도 Return 경계를 검사한다. 중립 모델은 Debug/ReleaseFast 각각 실행한다.
제품 변이와 실제 OS 입력/후보창 검증은 [구현 계획](plans/recovery-picker-ime.md)을 따른다.

신뢰·환경 이름 목록 IME: `mise exec -- zig build test-trust-picker-ime -j2`는 두 모드의 범위·owner·실패 원자성과
후보 Return/관리·닫기 경계를 확인한다. 실제 후보창과 사용자 신뢰/환경을 쓰지 않는 격리 절차는
[구현 계획](plans/trust-picker-ime.md)을 따른다.

- 파싱 main queue·문서 수명: `mise exec -- zig build test-editor-parse-runtime test-editor-parse-host test-editor-parse-main-queue -j2`(macOS). [실행 범위와 결함 대조](../tools/editor-parse-runtime/README.md). 일반 입력·표시 경로 전환 전 단계다.

- 파싱 요청 상태 조회 검증: `python3 tools/editor-parse-runtime/review.py --scope observation --output <새 외부 경로> --deps <기존 의존성 경로> --cache <외부 캐시>`. 일반 입력 경로 전환 없이 대기·실패·재시도·옛 결과 차단을 검사한다.

- 파싱 결과 보유·반환: `python3 tools/editor-parse-runtime/review.py --scope leases --output <새 외부 경로> --deps <기존 의존성 경로> --cache <외부 캐시>`. 소비자 반환 전 퇴역·종료와 현재 입력 검증을 실제 worker C 장벽 및 Apple 전달로 검사한다.

- 완료 트리의 뷰 설치: `mise exec -- zig build test-editor-parse-view -j2`(macOS)는 제품 상태 4개·root 초기화 1개를 실행한다. 독립 결함 대조는 `tools/editor-parse-runtime/review.py --scope view`를 따른다. 일반 입력·화면 배선 전환 검증과는 구분한다.

- 공유 파싱 요청: `tools/editor-parse-runtime/review.py --scope sharing`은 Runtime 12개·host 6개와 실제 Apple 전달에서 동일 입력 재사용·입력 변경 게시·닫기 뒤 재요청을 검사한다. 새 외부 output/deps/cache 인자는 기존 runtime 안내를 따른다.

### 코드 액션 응답 출처

`mise exec -- zig build test-editor-code-action-encoding -j2`와 `-Doptimize=ReleaseFast`는
실제 재시작과 UTF-8/UTF-16 협상 뒤 ready 항목의 원래 인코딩·새 resolve·새 메뉴를 24조건으로 검사한다.
행동 4개와 초기화 4개(총 8개)이며 [결과 인코딩 범위](plans/lsp-code-action-result-encoding.md)를 따른다.

`mise exec -- zig build test-editor-code-action-menu-snapshot -j2`와 `-Doptimize=ReleaseFast`는
표시된 ready/lazy 메뉴와 새 목록 대기·버려진 응답·할당 실패·정상 게시를 24조건으로 검사한다.
행동 2개와 초기화 4개(총 6개)이며 [메뉴 버전 검증](plans/lsp-code-action-menu-snapshot.md)을 따른다.

`mise exec -- zig build test-editor-code-action-origins test-editor-save-pipeline -j2` — 같은 exe/seq의 다른 root 응답 격리와 주/보조 서버 합산·resolve·저장 회귀. [계획](plans/code-action-response-origin.md)을 따른다.

- 코드 액션 resolve 출처·수명: `mise exec -- zig build test-editor-code-action-origins test-editor-workspace-edit -j2`; 공유 순수 판정은 `mise exec -- zig test src/session/editor/ops/lsp_response_owner.zig`. [계획](plans/code-action-resolve-origin.md)을 따른다.

- 편집기 Cmd+화살표 줄 경계: `mise exec -- zig build test-editor-command-line-contract test-editor-command-line-boundaries -j2`. 실제 줄바꿈·자동 줄바꿈 경계·caret 그리기를 검증한다. 제품 입력 검사는 macOS 전용이다.


## 일반 입력의 실제 표시 지연 비교

ReleaseFast 외부 사본에서 실제 OS HID 게시·문서 판·Metal drawable 표시를 연결한다.
[준비·실행·완전한 A/B 묶음 검증](../tools/editor-input-latency/README.md)과
[계획 및 사전 실행 범위](plans/editor-input-latency.md)를 따른다. 제품 소스나 기본 빌드는 바꾸지 않는다.

고정 주기의 외부 ASCII 연타는 `prepare.py --stream`으로 별도 사본을 만든 뒤
`python3 tools/editor-input-stream/run.py --build <사본> --output <새 외부 경로>`로 실행한다.
`python3 tools/editor-input-stream/verify.py <결과 경로>`로 전체 요청 행렬과 원시 기록을 다시 검사한다.
`python3 -m unittest discover -s tools/editor-input-stream -p 'test_*.py'`는 SDK 없는 계약 검사다.
메인 정지·표시 관측 제거·입력 누락 대조와 PID 대상 게시의 한계는
[독립 생산자 계약](../tools/editor-input-stream/README.md)을 따른다.

준비 뒤 메인 스레드 조사는 `python3 tools/editor-input-attribution/collect.py --build <불변 사본> --output <새 외부 경로>`와
`python3 tools/editor-input-attribution/analyze.py <수집 경로> --output <새 외부 분석 경로>`로 실행한다.
SDK 없는 계약은 `python3 -m unittest discover -s tools/editor-input-attribution -p 'test_*.py'`다.
기록 시작 통지·환경 허용 목록·주소 재해석·진단 모집단의 한계는 [조사 계약](../tools/editor-input-attribution/README.md)을 따른다.


`mise exec -- zig build test-editor-process-spawn`은 macOS에서 LSP·formatter의 실제 자식 상태를
Debug와 ReleaseFast 각각 20 compiled / 20 passed로 검사한다. 독립 C probe로 그룹·FD·cwd·argv·환경을
확인하고, 누락 실행 파일/디렉터리·권한·NUL·닫힌 stdio·높은 주변 FD·FD 고정 중 자원 고갈·OOM·시한을 검사한다.
macOS-only CI에는 선택된 optimize 모드가 포함된다. 이는 프로세스 계약 검사이며 GUI/LSP protocol 검증과 구별한다.

## macOS CI 게이트 분할

`mise exec -- zig build test-macos-only`는 로컬 전체 검사를 유지한다.
`-Dmacos-only-shard=0/3`으로 CI의 한 샤드를 선택한다(인덱스 0·1·2).
`zig build plan-macos-only`는 실행 없이 실제 그래프를
`zig-out/macos-only-manifest.json`에 기록한다. 전체 plan과 세 샤드 plan을 각각 보관한 뒤
`python3 tools/ci/macos_shards.py plans full.json part0.json part1.json part2.json`으로
누락·중복을 확인한다. `compile-macos-only`는 같은 선택의 Zig compile prerequisites만
빌드한다. 테스트 실행이 warm 그래프에 포함되면 빌드 설정이 실패한다.

### 앱 판정자는 스위트로 센다

앱 크기 모듈을 **이름 필터만 바꿔** 다시 컴파일한 판정자(IME·inspector·원격·자동화·복원·보존 18 묶음, 이름 383 개)는
`test-macos-only` 가 아니라 `test-macos-app-host-abi` 끝의 `test-macos-app-suite-judges` 에서 센다. 그 시험들은 전수 스위트가
같은 Debug 로 이미 도니, CI 가 필터 바이너리를 하나씩 더 컴파일할 까닭은 «몇 개가 통과했나» 뿐이었다. 지금은 스위트가 끝난 뒤
**같은 바이너리**를 묶음마다 새 프로세스로 띄워 이름을 고르고 `--maru-expect-passed` 로 센다 — 판정자가 사라지거나 SKIP 되면
그대로 빨개지고, 컴파일은 0 이다.

- 배선은 한 줄이다: `const suite_x = app_suite.add(run_x, 통과 수);` 와 `app_suite_judges.dependOn(&suite_x.step);`
  (`build/support.zig` `SuiteRecount`). 필터는 손 단계의 바이너리에서 그대로 읽고, 수도 두 쪽에 같이 걸린다 — 판정자를 더하면 그 수 하나만
  고친다. 수는 이름 있는 시험만이다.
- 손으로 부르는 단계(`test-trust-picker-ime` 등)는 예전처럼 작은 바이너리를 컴파일한다. 스위트 하나를 컴파일하는 값이
  필터 바이너리의 네 배(로컬 CPU 146 초 대 36 초, 메모리 7 GB)라 고쳐 가며 돌리기에는 그쪽이 빠르다.
- **샤드에 두지 않은 까닭**도 그 값이다: 샤드에 두면 스위트를 그 기계에서 한 번 더 컴파일해야 한다(file explorer 잡에는 이미 있다).
- 옮기지 않는 것: 스위트에서 SKIP 되거나(env·fixture) 스위트에 없는 시험이 든 단계(`test-agent-hook-wiring` 등). 옮길 때는 두 바이너리가
  고르는 이름을 먼저 대조한다.

CI의 `macOS-only gates`는 세 worker의 manifest와 실행 receipt를 검증하는 필수 집계다.
검증된 같은 tree의 main push만 compile-only로 캐시를 보충한다. PR·수동·미검증 main은
실제 검사와 SSH/진단/원격 SCM 추가 검사를 실행한다. 캐시는 샤드당 1 GiB로 main만 저장한다.
`mise exec -- python3 -m unittest discover -s tools/ci -p test_macos_shards.py`는
신뢰 조건·누락/중복·실패/취소·부분 재실행·캐시 writer 조건을 검사한다.
[설계와 검증 범위](plans/ci-macos-gates-shards.md)를 따른다.


`mise exec -- zig build test-pty-stdio -j2`는 macOS 실제 PTY를 Debug·ReleaseFast 각각
53개로 검사한다. ACK 없는 즉시 종료·FD 조합·byte-exact 큰 출력·pending-output close·tty reference open 실패를 포함하며 [초단명 출력 계획](plans/pty-short-exit-output.md)을 따른다. 기존20개와 [fork 초기화 실패 전달](plans/pty-fork-setup-status.md)의
28개 stage/errno·프레임·timeout/회수·동시 spawn 및 부모 지연/report ACK 1조건이다.
프로브의 측정과 종료 수명은 [PTY 보고 경계](pty-operating-model.md#표준-입출력-프로브의-보고수명-경계)를 따른다.
`MARU_INTERACTIVE_SHELL=/bin/sh mise exec -- zig build test-pty -j2` 및 `-Doptimize=ReleaseFast`는
사용자 dotfile에 의존하지 않는 통합 대조군이다. 기본 opt-in 실행은 SHELL/MARU_INTERACTIVE_SHELL을
따라 사용자의 대화형 셸을 실행하므로 그 결과는 이 대조군과 구별한다.

## PTY native spawn 비교 PoC

`python3 tools/pty-spawn-poc/run.py --output /tmp/maru-pty-poc-new`는 macOS에서
21조건 × 4방식 × C O0/O2의 관측 원문을 새 외부 디렉터리에 보관한다.
[도구 설명](../tools/pty-spawn-poc/README.md)과 [결과 해석](plans/pty-native-spawn-poc.md)을 따른다.
제품 테스트와 기본 CI gate를 대체하지 않는다.

## PTY helper 실제 셸 수명 PoC

`python3 tools/pty-spawn-poc/lifecycle.py --output /tmp/maru-pty-lifecycle-new`와
`python3 tools/pty-spawn-poc/lifecycle_controls.py --output /tmp/maru-pty-lifecycle-controls-new`는
[20개 독립 계약·환경 제외·설계 검토안](plans/pty-helper-lifecycle.md)을 따른다.
기본 bash만 실행하며 zsh는 clean host에서 명시 opt-in이다. 제품 E2E로 세지 않는다.

## PTY resize 재기록 인과 대조

`python3 tools/pty-spawn-poc/resize_study.py --output /tmp/maru-resize-new --mode fork`와
`--mode spawn-helper`는 소유한 actor 사본에서 세 syscall 순서를 비교한다.
`resize_review.py --study <결과>/study.json --output <새 파일>`은 실측 손상을 거부한다.
[설치 셸 보존·진단 범위와 해석](plans/pty-resize-overwrite.md)을 따른다.

`mise exec -- zig build test-editor-code-action-restart-data -j2`와 `-Doptimize=ReleaseFast`는
실제 fake 서버의 토큰 registry와 PID 교체를 통해 옛 lazy 항목의 전송 차단, 새 목록 선택·Undo,
연결 번호의 미설정/PID 재사용 모델/다른 launch 대조를 검사한다. gate는 7개(행동 3개와 초기화
4개)를 강제한다. 숫자 발급·고갈·일치는 `mise exec -- zig test src/session/editor/ops/lsp_response_owner.zig`로
검사한다. [정책과 증거 경계](plans/lsp-code-action-restart-data.md)를 따른다.

### MCP 세션 조회·호출 수명

`zig build test-mcp-session-metadata`는 조회·취소의 독립 가설 10묶음(등록 20개 중 선언 재고 7개)과 실제 MCP 프로세스·격리 Unix 소켓 14건을 검사한다. [검증 범위](plans/mcp-session-tools.md).

## CLI·MCP 앱 제어 집중 검증

`zig build test-automation-control test-automation-host-contracts test-automation-mcp-contracts test-automation-native
 test-automation-observer-attach -j2`는 공통 명령/키/캡처·raw ring, MCP 대응표, Native 어댑터,
격리 daemon observer의 RPC 모드·읽기 전용 연결을 검사한다. 이 결과가 GUI 실행 증거는 아니다.
`test-automation-host-contracts`는 중립 host 계약 전체 26개(런타임 제어 계약 2개 포함)를
실행해 태그 번호·개수·요청 family와 capture codec의 정상/거부 경계를 검사한다.

`python3 tools/test-automation-native-app.py --output /tmp/maru-automation-<고유값>
 --app <검증용 maru-macos-app> --cli <같은 빌드의 maru> [--persistent]`는 별도 HOME·설정·
host root의 실제 AppKit 앱과 foreground PTY에서 CLI·MCP를 실행한다. 전역 사용자 앱이나
이름으로 찾은 프로세스를 종료하지 않는다. 실행별 driver.py와 요청/응답을 보존하며 자기 앱과
자기 host lock으로 확인한 자식만 종료한다. 상세 계약과 남은 gate는
[앱 제어 계획](plans/cli-mcp-app-control.md)을 따른다.

`tools/test-automation-capture.py`·`tools/test-automation-output.py`·`tools/test-automation-events.py`는 `--cli <maru>
 --output-dir <증거 폴더>`로 합성 peer의 잘못된 청크·길이·순서·취소 결과를 검사한다.
이 테스트는 Native 출처 인증 증거가 아니며, 성공 시에만 완전한 결과를 내는 전송 계약을 고정한다.

`zig build test-automation-transport -j2`는 위 세 합성 peer 검사를 같은 CLI 산출물로 실행하며
기본 test와 macOS-only test에도 연결된다. 합성 전송 검사는 Native 앱 인증을 대신하지 않는다.

`python3 tools/test-agent-hub-lifecycle-app.py --app <후보 앱 실행 파일> --cli <같은 빌드 maru> --scenario <move|stop|stop-idle|stop-sibling|worker-exit-idle> --output <새 경로>`는
별도 HOME/host의 실제 AppKit/PTY/CLI/MCP를 통해 창 이동 후 원래 창 종료, 작업 목록의 ✕ 가 띄우는 종료 확인의
취소(안 죽는다)/승인(죽는다), 확인 없는 `hub stop`, 첫 MCP 호출 전 종료와 후속 큐 재개를 검사한다. provider는 결정적인 합성 프로세스이며 실제 모델 호출과 구별한다.
각 실행은 순차 실행하고 기존 출력 경로를 덮어쓰지 않는다.

에이전트 허브의 pane/status bar clip 회귀는 `mise exec -- zig build test-agent-hub-viewport`로
실행한다. `tools/test-agent-hub-parallel-app.py --restart --screenshot --resize-stress`는
별도 `--app`, `--cli`, `--output`을 받아 실제 AppKit/PTY와 결정적 provider를 사용한다.
모델 API 응답 검증과 구별하며, 실행 중인 사용자 앱과 독립된 runtime/HOME을 만든다.

`tools/test-agent-view-app.py --app <앱 실행 파일> --cli <동일 빌드 maru> --output <새 경로> --screenshot`는
격리 AppKit/PTY에서 총괄·실행이 작업 목록의 줄로 보이고 눌러서 그 터미널로 가는지, 숨기기·Cmd+W·동일 프로세스·저장 복원을 검사한다.
작업 프로세스가 MCP로 자기 Pane을 분할하면 별도 CLI 관측자가 워크스페이스 분류, 형제 터미널 생성,
⌘1~3 전환, 실행 기록의 대상, 종료와 재시작 뒤 남은 탭을 대조한다. `result.json`에 검사 결과를,
`split-layout.json`에 분할 직후 구조를 기록한다. 화면은 `agents.png`와 `split.png`로 남긴다.
`tools/test-automation-close-app.py`의 같은 인자는 CLI/MCP 종료가 running-job 확인창 없이 정확한
프로세스를 끝내고 일반 GUI 종료 확인은 유지하는지 검사한다. 두 도구 모두 fixture provider로 실제 AI와 구별한다.

`tools/test-automation-close-app.py --last-app`는 같은 앱/CLI/output 인자로 유일한 Term이 자기
종료를 요청했을 때 외부 프로세스에서 PID 소멸을 검사한다. 요청자 응답에 의존하지 않는다.
`tools/test-agent-hub-real-ai.py --exchange --persistent --close-target`는 실제 모델의 MCP
session_close, pane 제거, 원래 PID 종료와 완료 lease까지 검사하는 opt-in 확장이다.

혼합 허브 장기 검증: `python3 tools/test-agent-hub-stability-app.py --app <앱 실행 파일> --cli <maru> --output <새 증거 경로> --cycles 20 --restart-every 3 --screenshot --ack-restore-info`. 동일 host의 독립 hub 2개를 유지하며 running/queued 취소·retry·native settlement·창 이동·정상 Quit/복원을 섞는다. fixture provider와 실제 모델 API를 구분한다.

앱의 초단명 C target 관측: `python3 tools/test-pty-fast-output-app.py --app <앱 실행 파일> --cli <maru> --output <새 경로> --samples 20 --screenshot`. C subprocess가 ACK/sleep 없이 실제 종료한 뒤 살아 있는 terminal owner의 AppKit host/core/CLI viewport에서 stdout/stderr를 확인한다. 별도 leader-exit target의 history 거절 또는 자동 제거 뒤 sibling의 host history 조회를 확인하고 fixture surface만 정리한다. PTY leader의 즉시 종료 출력 보증은 PTS22/PTS23으로 분리한다.

- 종료된 stream의 capture 거절이 공유 연결을 poison하지 않는지: `mise exec -- zig build test-session-host-capture-rejection` (Debug/Fast 각2개). 실제 앱의 viewport 출력 보존과 history 거절 뒤 sibling 동작은 `tools/test-pty-fast-output-app.py`로 구분해 검사한다.


에이전트 작업 목록 경계·실행 정책 회귀: `mise exec -- zig build test-agent-hub test-agent-hub-native`
(각49개/42개). `tools/test-agent-task-list-app.py --app <실행파일> --cli <maru> --output <새 경로>
--provider claude|codex`는 작업14개의 기본 위험 모드 실제 argv, controller 변경 거절과
위임, 그리고 작업 목록(긴 한글 제목의 터미널14개)의 스크롤·굴린 자리의 클릭·작업↔워크스페이스 전환·세 가지 창 크기에서
줄 순서가 그대로인지를 실제 AppKit에서 확인한다. `--standard-mode`는 선택한
provider의 위험 모드만 꺼서 독립 설정을 확인한다. 이미지의 겹침 여부는 native 경계 회귀와 PNG 리뷰를
함께 판정하며 합성 provider 성공을 실제 모델 응답 검증으로 세지 않는다.
