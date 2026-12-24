# 필수 프로젝트 규칙

Maru에서 작업하는 모든 에이전트와 개발자는 이 규칙을 따른다.

## 기본 규칙

- `.mise.toml`에 지정된 Zig 0.17.1을 사용한다.
- 외부 터미널/파서(Ghostty, GNOME vte, Alacritty, libvterm, xterm, kitty, WezTerm 등)는 `references/` 아래 read-only 참고 자료로만 사용한다. `references/`는 git에 커밋하지 않는 로컬 체크아웃이며, 레퍼런스 소스를 읽는 일은 이 경로에서만 한다. 공개 명세와 오라클을 무엇을 어디서 받는지는 [레퍼런스와 공개 명세](references.md)를 단일 출처로 둔다(`sh tools/fetch-references.sh`).
- 어떤 레퍼런스의 소스코드도 Maru에 복사하지 않는다. 특히 GNOME vte, kitty처럼 copyleft(LGPL/GPL) 라이선스인 레퍼런스는 구현 유도를 위해 소스를 열람하지 말고 최종 화면 동작 비교(오라클)로만 사용한다.
- Maru 터미널 코어의 "clean-room"은 공개 명세 기반 독립 재구현을 뜻한다. 구현은 ECMA-48, vt100.net DEC ANSI state machine, xterm ctlseqs 같은 공개 명세에서 유도하며, 레퍼런스의 코드 표현(자료구조 레이아웃, 함수/이터레이터 구조)을 그대로 옮기지 않는다. 이 원칙은 VT/parser뿐 아니라 renderer, storage, platform interop에도 적용한다. 레퍼런스별 허용 상호작용은 [오라클 비교 테스트 전략](oracle-testing.md#레퍼런스-라이선스와-허용-상호작용)을 따른다.
- **터미널 동작은 단일 표준이 없는 경우가 많다.** OSC 7(cwd)·OSC 133(semantic prompt)·OSC 52(clipboard) 등 상당수는 ECMA-48이 아니라 VTE·iTerm2·xterm·kitty가 각자 만든 사실상 표준이고 서로 미묘하게 다르다. 이런 동작을 추가·변경할 때는 (1) 무엇을 베이스로 했는지(공식 명세면 조항, 사실상 표준이면 누가 정의했고 어느 터미널이 채택했는지)와 (2) 레퍼런스 간 동작이 갈릴 때 어느 쪽을 왜 택했는지를 코드 주석·해당 docs 문서·PR 본문에 모두 남긴다. 근거 없이 동작을 고르지 않는다(예: `input.page-keys` 기본 `scroll`은 Terminal.app/iTerm2 관례를 택하고 xterm `passthrough`는 opt-in으로 둔 결정을 문서·PR에 기록). 베이스로 삼는 명세/오라클을 어디서 받는지는 [레퍼런스와 공개 명세](references.md)를 단일 출처로 둔다.
- 터미널 코어 API는 Maru 내부 facade 뒤에 둔다.
- 변경은 PR 없이 `main`에 직접 푸시한다(2026-12-22 사용자 결정). 푸시 전에 그 변경에 맞는 게이트(`fmt-check`·`tools/ci/per-commit-boundaries.sh`·`zig build check-boundaries`·관련 시험, 문서면 `check-doc-links`·`check-doc-line-refs`)를 돌리고, `origin/main`이 작업의 base 그대로인지 확인한다. 커밋 메시지에 의도와 검증(실행한 명령과 결과)을 적고, 푸시 뒤 main CI 결과를 확인한다.
- 커밋 메시지는 conventional-commit prefix(`feat`/`fix`/`docs`/`test`/`refactor`/`build`/`ci`/`chore`)를 쓴다.
- 브랜치 이름은 `type/kebab-설명` 형식을 쓴다(예: `refactor/surface-rename`).

## 의존성

- 런타임 의존성(`build.zig.zon`의 `dependencies`)은 기본 0으로 둔다. 새 런타임 의존성을 추가하려면 먼저 사용자와 논의한다.
  - **현재 예외 4건.**
  - **예외 ①: tree-sitter**(편집기 syntax 1층 — 2026-08-09 사용자 논의를 거친 결정, [native-editor-visual-mapping.md](native-editor-visual-mapping.md) §5.3). 코어와 언어별 grammar가 바이너리에 링크되므로 라이선스·attribution은 [third-party 라이선스](third-party-licenses.md)가, 번들 언어 목록은 [네이티브 편집기 구현 계획](plans/native-editor.md)이 소유한다. "기본 0"의 규율은 그대로다 — 이 예외가 다음 의존성의 선례가 되지 않는다.
  - **예외 ②: wuffs**(PNG 디코드 — 2026-09-14 사용자 논의를 거친 결정, [터미널 입력·프로토콜 계획](plans/terminal-input-and-protocols.md) §kitty graphics PNG). 판단 근거는 이 코드가 다루는 것이 신뢰 경계 밖의 바이너리라는 점이다 — PTY·원격이 보내는 PNG 를 우리가 손으로 파싱하면 OOB·정수 넘침을 앞으로 계속 우리가 지켜야 한다. wuffs 는 메모리 안전이 언어 차원에서 증명되는 코덱 전용 언어의 산출물이고, Ghostty 도 같은 선택을 했다. 대가는 한 번 내는 크기 비용이다(실측: wasm 배포물 brotli 53 KB → 88 KB). exe·wasm 양쪽에 링크되므로 라이선스 동봉 의무는 [third-party 라이선스](third-party-licenses.md)가 소유한다.
  - **예외 ③: PCRE2**(편집기 정규식 찾기·바꾸기 — 2026-09-28 사용자 논의를 거친 결정, [시각 매핑 §5.1](native-editor-visual-mapping.md)). lookaround·역참조와 캡처 바꾸기를 자체 엔진 없이 제공한다. 8-bit 정적 링크·JIT 비활성·매치 한도를 적용하며, 배포 라이선스는 [third-party 라이선스](third-party-licenses.md)가 소유한다.
  - **예외 ④: ripgrep**(프로젝트 디스크 검색 — 2026-10-07 사용자 승인: “VS Code와 동일하게, ripgrep 사용”). 공식 15.2.0 macOS 배포물을 버전·해시로 고정하고 `vendor/ripgrep/`에 저장한다. 디스크는 rg `--engine=auto`·JSON, 열린 문서는 기존 편집기 모델을 우선하는 구성이며 별도 실행 파일이다. 번들·서명·attribution은 [제3자 라이선스](third-party-licenses.md), 단계와 검증은 [프로젝트 검색 계획](plans/editor-project-search.md)이 소유한다. 사용자 PATH의 rg를 자동 실행하지 않는다.
  - **예외 ⑤: CEF(Chromium Embedded Framework)**(웹 OSR 백엔드 — 2026-09-24 사용자 논의를 거친 결정, [웹 OSR 백엔드 구현 계획](plans/web-osr-backend.md)). `build.zig.zon` 의존성은 아니지만(처음 배포본이 `.tar.bz2` 라 `zig fetch` 가 못 풀었다 — 실측. 156 부터 `.tar.xz`) 사용자 기계에 설치되는 외부 코드라 이 규칙의 취지에 든다. maru 앱에는 링크하지 않고 별도 sidecar 프로세스(`maru-web-host`·`maru-web-helper`)만 쓴다. 빌드는 opt-in 이다 — SDK 는 받기 스크립트가 해시를 확인해 캐시에 두고, 기본 `zig build`·`mise run check` 는 CEF 없이 돈다. 헤더도 저장소에 넣지 않는다. 버전은 156.0.35 에 고정하고 올릴 때 회귀 시험을 다시 돈다. 대가는 설치 크기(프레임워크 약 343MB)와 브라우저당 메모리(약 66MB)다. 라이선스·attribution 은 배포 단계(W7)에서 [third-party 라이선스](third-party-licenses.md)가 소유한다. "기본 0"의 규율은 그대로다.
- **CI 는 의존성을 내려받지 않는다.** `build.zig.zon` 의 모든 의존성 tarball 은 `vendor/zig-packages/<hash>.tar.gz` 로 저장소에 있고, Zig 를 설치하는 모든 CI 스텝 바로 다음에 `tools/ci/prime-zig-packages.sh` 가 그것을 Zig 전역 패키지 캐시에 채운다. 외부 다운로드가 끊겨 잡이 빨개지는 일(2026-09-29 `HttpConnectionClosing`)을 원리상 없애기 위해서다. 의존성을 추가·변경·삭제하면 `sh tools/ci/vendor-zig-packages.sh` 로 사본을 맞춘다 — 빠지거나 남으면 check-boundaries(`ci_zig_package_prime_boundary`)와 CI 의 채우기 스텝이 실패한다.
- dev/test/CI 의존성(외부 오라클의 libvterm, Ghostty libghostty-vt, Alacritty alacritty_terminal 등)은 opt-in으로만 쓰고 기본 `mise run check` 경로에 넣지 않는다.
- 외부 reference를 추가하거나 필수 의존성으로 승격하는 규칙은 [레퍼런스와 공개 명세](references.md)·[오라클 비교 테스트 전략](oracle-testing.md)을 단일 출처로 둔다.
- 배포물(`.app`/`.dmg`)에 번들·재배포하는 제3자 자산(폰트 등)은 재배포·임베드가 허용된 라이선스만 쓰고, 라이선스 파일 동봉·원본 무수정·RFN 처리·attribution 갱신 규칙은 [third-party 라이선스](third-party-licenses.md)를 단일 출처로 둔다.

## 문서와 설명

- 새 코드에는 초보자가 의도를 이해할 수 있는 주석을 남긴다.
- 주석은 코드가 무엇을 하는지보다 왜 존재하는지를 설명해야 한다.
- 구현을 진행할 때마다 관련 문서가 실제 코드와 맞는지 확인한다.
- PR 설명, 문서 정합성, 코드가 문서와 달라졌을 때의 처리는 [PR 체크리스트](pr-checklist.md)를 단일 출처로 둔다. 같은 규칙을 이 문서에 중복해서 적지 않는다.

## 전략 유지

- 모든 PR은 기존 전략에 지장이 없는지 평가하고, 기존 전략을 수정해야 하면 임의로 바꾸지 말고 사용자와 먼저 논의한다.
- 한계를 숨기고 구현을 계속 밀어붙이지 않는다. 예상하지 못한 한계나 문서와의 차이가 드러나면 즉시 사용자에게 보고한다.
- PR 본문 양식, 전략 영향 평가 기준, 전략 수정 규칙, PR 메타데이터(라벨·assignee)는 [PR 체크리스트](pr-checklist.md)와 `.github/pull_request_template.md`를 단일 출처로 둔다.

## 버그 수정

- 버그는 증상이 아니라 루트커즈를 고친다.
- 구조가 원인이면 구조를 바꾼다.
- 임시 패치가 필요할 때도 왜 임시인지, 루트커즈 수정 계획이 무엇인지 보고한다.

## 리베이스와 머지

- **충돌은 발생한 커밋에서 고친다. 팁에서 고치지 않는다.** 팁에서만 고치면 작업 트리는 초록이어도 중간 커밋이
  빌드되지 않은 채 남아 `git bisect`·커밋별 CI·그 지점 체크아웃이 실패한다. 고친 팁 트리만 보고 끝났다고
  판단하지 않는다.
- **자동 해소를 믿지 않는다.** git 은 두 쪽이 같은 블록의 다른 절반일 때도 마커 없이 이어 붙인다. 그 결과는 마커
  검사(`tests/boundary/conflict_markers.zig`)도 `git status` 도 통과하고, 컴파일러만 잡는다. 리베이스 뒤에는
  `git grep '^<<<<<<< '` 만으로 끝내지 말고 반드시 빌드까지 돌린다.
- **여러 커밋을 리베이스했으면 중간 커밋도 게이트로 본다.** 중간 커밋을 체크아웃해 `zig build check-boundaries`
  까지 돌린다. `zig ast-check` 는 문법·AstGen 만 보므로 낡은 digest 원장을 못 잡는다.

  **CI 가 중간 커밋이 깨지는 흔한 두 형태를 대신 잡는다** — `tools/ci/per-commit-boundaries.sh` 가 PR 범위를 훑어
  ① 원장만 고치는 커밋(수렴을 뒤로 미룬 서명)과 ② 파싱 안 되는 `.zig` 를 찍는다. 커밋마다 게이트를
  돌리지는 않는다: 실측으로 커밋당 3분 48초였고 그 조건이 최근 60 커밋의 38% 에 걸려 못 쓸 비용이었다.
  두 서명은 `git` 과 `zig ast-check` 만으로 초 단위다.
  그 밖의 이유로 중간 커밋이 빨간 경우는 안 잡힌다 — 그래서 손으로 확인하는 규율이 없어지지 않는다.
  로컬에서 리베이스한 직후가 고치기 가장 싼 시점이다.
- **digest 원장 수렴은 그것을 유발한 커밋에 넣는다.** 별도 "원장 맞추기" 커밋을 팁에 얹으면 그 앞 커밋들이
  전부 게이트 빨간 상태로 남는다. 리베이스로 값이 또 움직이면
  `git rebase -i` 의 fixup 으로 해당 커밋에 접어 넣는다.
- 리베이스 뒤에는 원장을 다시 수렴시킨다. digest 원장(`external_source_digests.zig`)만이 아니라
  개수 원장도 같은 축이다 — `i18n_literals.zig` 의 `header_total` 은 main 이 한국어 리터럴을 하나
  늘리는 것만으로 어긋난다. 2026-08-21 에 그렇게 CI 가 깨졌다: 리베이스 전에 돌린 게이트가 초록이라
  그대로 밀었고, 리베이스가 가져온 항목 하나 때문에 `원장 합계가 183 인데 이 파일 머리는 182 라고 적었다`
  로 죽었다. 규율은 하나다 — 게이트는 리베이스 뒤에 돌린다. 리베이스 전 초록은 다른 트리의 결과다.
- **해시는 잘린 것을 쓰지 않는다.** 충돌을 손으로 풀 때는 게이트가 내는 전체 64자 값을 쓴다. 도구
  출력이 축약형을 보여 주던 시절에 잘린 해시를 커밋할 뻔한 사례가 있었고, 그 경우 게이트가 다시 빨개지는데
  원인이 "해시가 틀렸다" 로만 보여 찾기 어렵다.
- 원장 충돌은 `src/i18n.zig` 와 `src/platform/macos/app_session.zig` 두 항목에 몰린다. 원장 형식(충돌 빈도,
  `count` 와 `digest` 의 값어치, 반사 자리로 좁히는 안)의 분석은 [경계 원장 형식 분석](plans/boundary-ledger.md)이
  소유한다. 마스킹 규칙의 소유자는 [`tests/boundary/source_digest.zig`](../tests/boundary/source_digest.zig)다.
- **"확인했다" 고 적을 때는 무엇으로 확인했는지 적는다.** 더 약한 검사로 확인하고 "확인했다" 고만 적으면
  그 약함이 리뷰에 안 보인다. 검사 이름을 적는다.
- **파이프로 넘긴 명령의 성공을 그 파이프라인의 종료 코드로 읽지 않는다.** `zig build … | tail -20` 의 종료 코드는
  `tail` 의 것이다 — 빌드가 죽어도 0 이다. 2026-08-20 에 그 0 을 보고 "`check-boundaries` 전체 통과(exit 0)" 를
  커밋 메시지에 적었는데, 같은 출력의 마지막 줄이 `check-boundaries transitive failure` 였고 CI 의 `check` 도
  빨갰다. 판정은 종료 코드가 아니라 그 명령 자신의 출력에서 읽거나, `set -o pipefail` / `${PIPESTATUS[0]}` 로
  받는다.
- **가시성을 좁히기 전에 그 이름을 문자열로 찾는 도구가 있는지 본다.** `pub` 을 떼는 것은 컴파일러가 잡아
  주지만, 소스를 문자열로 훑는 게이트는 잡아 주지 않는다. 2026-08-21 에 `src/i18n.zig` 의 `pub const en/ko`
  를 닫았더니 `i18n_orphan_keys.zig` 가 `"pub const en: Table = .{"` 로 그 덩어리를 찾고 있었고, 못 찾으면
  덩어리를 안 빼고 지나가는 구조라 표의 선언이 전부 "참조" 로 세어졌다 — 고아 키가 하나도 안 잡히는 상태로
  조용히 초록이었다. 같은 파일의 `pub const Table` 은 `TableNotFound` 로 시끄럽게 죽어서 그제야 드러났다.
  둘은 같은 사고인데 하나만 소리를 냈다. 규율은 둘이다 — ① 가시성·이름을 바꾸면
  `git grep '"pub const <이름>'` 처럼 문자열 의존을 먼저 찾는다. ② 소스를 문자열로 훑는 스캐너는
  못 찾았을 때 통과하지 말고 실패해야 한다. ②는 한 번에 안 닫혔다 — 같은 게이트에서 "머리를 못 찾음"
  을 막자 "끝을 못 찾음" 이 남았고, 그것을 막자 "끝이 사라져 뒤쪽 덩어리까지 삼킴" 이 남았고, 그것을
  "삼킨 구간에 다른 머리가 있는가" 로 막자 마지막 덩어리에서는 뒤에 머리가 없어 다시 조용했다. 네
  번째에야 중괄호 짝으로 끝을 찾는 방식으로 한꺼번에 닫혔다. 규율은 이것이다 — 문자열로 구조를
  찾지 말고 구조로 찾아라. 갈래를 하나씩 막으면 다음 갈래가 남는다.

  새로 쓰는 검사 코드에도 이 규율을 먼저 적용한다. 예: 표의 사본은 머리 문자열이 아니라 필드 대입
  (`.key = "…"`, 참조가 아니라 선언)으로 판정한다.
- **컴파일러에게 물을 때는 "어느 컴파일인가" 를 본다.** `@typeInfo(...).decls` 로 공개 표면을 묻는 게이트를
  세웠는데, 그 답은 `builtin.is_test == true` 인 컴파일의 표면이다. 대상이
  `pub const x = if (builtin.is_test) A else B;` 로 갈리면 게이트는 제품에 없는 가지를 보고, 제품에만 있는
  공개 진입점은 영영 안 보인다(실측으로 세 게이트가 전부 초록이었다). 이 저장소는 그 갈림을 관용으로
  쓰므로, 그렇게 묻는 대상에서는 `is_test` 갈림 자체를 금지하는 편이 낫다 — 물음이 한 가지여야 답이
  하나다.

  `@hasDecl` 은 선언의 존재만 보므로 이 위험이 없다 — 현재 Zig 에는 `usingnamespace` 가 없어 선언 자체를
  컴파일 모드로 가를 수 없고, 값만 가르는 `pub const x = if (is_test) A else B;` 는 어느 모드에서든
  `@hasDecl` 이 참이다. 규율은 묻는 것이 컴파일 모드에 좌우되는지 먼저 본다이다.
- **브랜치를 합칠 때 `git reset --soft origin/main` 을 쓰지 않는다.** `origin/main` 은 그 사이 움직인다. 움직인
  자리로 soft reset 하면 인덱스는 내 트리 그대로이므로, 만들어지는 커밋이 그 사이 main 에 들어온 변경을 되돌린다.
  실제로 6 개 파일짜리 작업이 26 개 파일 · 1263 줄 삭제 커밋이 됐다(다른 사람이 머지한 것을 통째로 지우는 커밋이다).
  합칠 때는 내 브랜치의 머지 베이스(`git merge-base HEAD origin/main`)로 reset 하고, main 을 따라가는 것은
  그 뒤에 `git rebase` 로 따로 한다. 합친 뒤에는 `git diff --name-only` 로 내 파일만 있는지 반드시 본다.
- **되돌린 뒤에는 되돌아왔는지 본다.** `git checkout -- <파일>` 은 커밋된 판으로 되돌린다 — 그 파일에 아직
  커밋 안 한 수정이 있으면 그것이 함께 사라진다. 뮤테이션 테스트에서 이 명령으로 복구하다 게이트 수정본을 통째로
  날린 적이 있다. 뮤테이션은 커밋된 상태에서 하거나, 복구 뒤 `git diff`·내용 grep 으로 무엇이 남았는지 본다.

## 테스트와 E2E

- 동작을 구현 전에 표현할 수 있는 영역은 TDD를 기본값으로 둔다.
- 모든 테스트 파일은 그 테스트가 무엇을 증명하는지, 그리고 터미널에서 왜 중요한지 설명해야 한다.
- 소스를 글자로 훑는 경계 판정자는 존재가 아니라 효과를 고정하고, 더한 뒤 돌연변이로 확인한다. 단일 출처는 [PR 체크리스트](pr-checklist.md) "판정자 규율"이다.
- 모든 기능 영역에는 E2E 경로가 있어야 한다.
- 자동 E2E가 불가능한 영역은 완료 처리 전에 이유와 수동 검증 방법을 사용자에게 보고한다.
- terminal core, parser, renderer snapshot, PTY, workspace restore처럼 hot path나 반복 상태 변경이 있는 영역은 빠른 스트레스 테스트 또는 긴 soak 테스트 경로를 함께 고려한다.

## 관측 가능성

- 모든 기능은 처음부터 공통 관측 가능성을 고려해 설계한다.
- 디버그 이벤트, 구조화 로그, 스냅샷, 리플레이 trace, 테스트, 향후 inspector는 서로 다른 임시 포맷이 아니라 같은 도메인 데이터를 소비해야 한다.
- 기능 구현이나 버그 수정을 시작하기 전에 로그, 리플레이, 스냅샷, E2E 검증 경로를 먼저 정한다.
- 자동화 경로가 없으면 완료 처리 전에 한계로 보고한다.
- trace와 실패 산출물은 기본적으로 로컬 전용으로 둔다.
- 회귀 테스트 fixture로 추가할 때만 민감정보를 제거한 데이터를 git에 넣는다.

### 민감정보 redaction 기준 (단일 출처)

env override 저장, trace fixture, 실패 artifact는 모두 같은 redaction 기준을 쓴다. 포맷별로 키 목록을 따로 두지 말고 이 절을 단일 출처로 참조한다. 코드 미러는 중립 leaf `src/redact.zig`다(`sensitive_tokens`·`keyIsSensitive`·`hasSensitiveContent`·plain 가드 `guardFixture` — app/observability/config가 공유 import). trace fixture는 output이 이벤트 경계로 쪼개지므로 `observability.trace.guardFixture`(output 재조립 후 스캔)를 쓴다. 새 소비처는 새 목록을 만들지 말고 이 모듈을 import한다.

- key 이름에 다음 토큰이 들어가면(대소문자 무시, 부분 일치) 기본 redaction 대상이다: `TOKEN`, `SECRET`, `PASSWORD`, `PASSWD`, `COOKIE`, `KEY`, `AUTH`, `CREDENTIAL`, `SESSION`.
- redaction은 deny-by-default다. 위 목록은 최소 보장이며, 애매하면 남기지 말고 제거한다.
- `PATH`, `LANG`, `LC_*`처럼 명백히 안전한 값만 allowlist 후보로 둔다. allowlist는 구현 전에 사용자와 다시 확인한다.
- raw output bytes, cwd, command에 섞인 홈 디렉터리 경로·서버 주소·사용자 이름은 일반화하거나 익명화한다. trace는 `maru trace anonymize <in> [out]`(코드: `redact.anonymizeAlloc`·`observability.trace.anonymizeTrace`)이 홈 경로 세그먼트(`/Users/<X>/`→`/Users/user/`)·IPv4·`user@host.domain`·알려진 유저명을 자리표시자로 바꾼다(구조 보존 → 여전히 재생 가능). 이는 값 일반화이고, keyword-value secret(`TOKEN=…`) 차단은 `guardFixture`가 맡는다(역할 분리).
- sanitize 후에도 같은 replay/restore 결과가 나오는지 확인한다(익명화는 멱등·구조 보존이라 재생성 유지).

## 구조와 파일 분리

- 확장 가능하고 책임 경계가 명확한 구조를 유지한다.
- 한 모듈이 서로 무관한 책임을 갖기 시작하면 플래그를 추가하지 말고 모듈을 분리한다.
- 파일도 가능한 한 목적별로 나눈다.
- 하나의 파일이 parser, storage, encoding, logging처럼 서로 다른 이유로 변경되기 시작하면 facade는 유지하되 구현 파일을 목적별로 분리한다.
