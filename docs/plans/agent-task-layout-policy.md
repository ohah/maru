# 에이전트 작업 목록 경계와 실행 정책

## 사용자 범위

2026-12-07: 작업 현황과 워크스페이스 겹침 원인 수정, 대화 역할의 작업 위임,
Claude·Codex 모두 위험 모드 기본값 및 설정 지원. 사용자는 대화도 위험 모드로 실행하고
위임은 지침과 Maru API 차단으로 적용하는 선택을 명시했다. 별도 JSON 설정을 추가하지 않고
기존 config 스키마·설정 UI를 사용한다. 기존 허브 JSON 상태 형식은 바꾸지 않는다.

## 원인과 수정

실제 앱에 긴 한글 제목14개를 생성한 `baseline-list-02/tasks.png`에서 겹침을 재현했다.
UiNode의 text clip은 정확했으나 workspace는 resize 시 저장된 sidebar header 높이를 사용했다.
진단 실행은 stamped268/current308px였다. 대화에서 작업 현황으로 바뀌며 예약 영역이40px
늘었는데 workspace는 이전 경계에서 그려진 것이 원인이다. 그러므로 text clip만 검사하는
기존 native/순수 검사는 이 producer/consumer 불일치를 잡지 못했다.

`sidebar.rebuildSidebar`가 workspace publication·scroll clamp·paint 전에 현재 경계를 스탬프한다.
작업·설정 보기 전환을 resize 없이 수행하는 새 native 회귀는 수정 전 실패한다.
진단 API 필드는 제품에서 제거했으며 원본 어댑터와 실제 응답을 증거 폴더에 보존한다.

## 실행 정책

- provider별 기본값은 기존 schema의 toggle 두 개이며 기본 true다. 실행 중 CLI에는 소급하지 않는다.
- 실행 옵션은 argv로 전달하고 prompt 앞 `--`를 유지한다. 전역 provider 설정을 수정하지 않는다.
- controller는 코드·파일·셸·브라우저 작업도 위임하도록 지시한다. Maru 직접 변경 거절은 유지한다.
- 외부 CLI 자체의 직접 실행을 완전히 차단하는 보안 경계로 설명하지 않는다.

## 검증

증거: `/Users/yoonhb/Documents/maru-validation/agent-task-layout-policy-20261207`.
순수 geometry 검사와 실제 앱의 before/after를 구분한다. 두 provider × 위험 모드 on/off × 두 역할의
argv, 기본값 및 독립 설정, controller 직접 변경 거절 후 hub_submit 수행을 확인한다.
작업 목록·설정·대화 전환, 스크롤, 짧은 창과 resize를 실제 앱과 native 경계 검사로 대조한다.
최종 후보는 서로 다른 적대 조건20개 이상과 통합5회, 필수·활성 CI 뒤 PR/merge 상태를 확인한다.


## 로컬 후보 기록

Debug/ReleaseFast의 순수49개와 native42개가 통과했다. 새 native 경계 회귀의 수정 전 실패와
원시 binary를 보존했다. 마지막 앱 SHA-256은
`cb63e84b35c7a4e3661277b9a124e663cc21a6193fbabc31117a78493c1251a7`이다.
두 provider의 기본/해제 모드 각각을5회씩, 총20 AppKit 실행·280개 작업으로 확인했다.
설정 읽기·독립 기본값·실제 저장 및 reload, 긴 한글 제목, scroll, 보기 전환, 세 크기 resize,
controller 직접 변경 거절 후 위임이 포함된다. 실제 모델 Claude→Codex와 Codex→Claude도
위험 모드 argv를 유지한 채 위임·MCP 입력·캡처·대상 종료·native 종료까지 통과했다.
이는 통제된 두 작업이며 일반 성공률이나 물리 키보드 TUI 검증이 아니다.

첫 scroll 확대 fixture는 precise delta8px를 한 번 보내 한 줄에도 못 미치는 입력을 줬다.
이를 제품 실패로 세지 않고 실제 한 줄보다 큰80px 입력으로 고쳤으며 두 cohort를 보존했다.
이전 real-AI fixture의 read-only 강제는 제품 위험 모드와 충돌하므로 제거했다. controller의
native command/file-change 실행이 없고 실제 hub 제출과 worker 수행이 있었는지 trace로 확인한다.
전체 경계·필수/활성 CI와 최종 머지는 이 변경 PR의 checks/merge 기록을 단일 출처로 따른다.
