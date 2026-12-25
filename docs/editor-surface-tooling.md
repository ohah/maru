# 에디터 Surface — diff/git API·빌드·LSP (§6~§8)

bounded diff/git API, 빌드·에디터 엔진·CSP gate, 포맷·린트·LSP seam의 계약이다.

> **절 번호는 파일을 넘어 이어진다.** 본문이 `§3.5`처럼 절만 가리키면 아래에서 소유 파일을 찾는다 — §1·§2·§4·§5·§10·§11 [editor-surface.md](editor-surface.md) · §3~§3.4 [권장 구조](editor-surface-structure.md) · §3.5 [도크 소스 컨트롤 뷰](editor-surface-dock.md) · §6~§8 [diff·빌드·LSP](editor-surface-tooling.md) · §9 [단계 계획](plans/editor-surface.md)

## 6. bounded diff/git API

전체 저장소의 before/after blob을 한 응답에 싣는 `diff.read`는 사용하지 않는다.

- `diff.list`: `{path, old_path?, status, binary, before_size, after_size, added_lines, removed_lines, hunk_summary?}` metadata를
  pagination해서 반환한다. **`added_lines`/`removed_lines`는 필수**다 — 도크 목록 행이 항상 `+N -N`을 그리기 때문이고(§3.5),
  출처인 `git diff --numstat`이 그 값을 공짜로 준다. binary는 numstat이 `-`를 주므로 숫자 대신 `binary=true`로 옮긴다.
- `diff.list` 첫 응답은 `diff_snapshot_id`와 stable cursor를 발급한다. pagination 중 index/worktree가 바뀌면 서로 다른 시점의 목록을 섞지 않고 `stale_snapshot`으로 다시 시작하게 한다.
- `diff.open`: `{diff_snapshot_id, path}`로 한 파일의 original/modified를 명시적 byte 상한 안에서 반환한다. 너무 크거나 binary면 typed `too_large`/`binary` 결과와 external-open fallback을 준다.
- UI bridge와 외부 socket은 같은 의미 DTO를 쓰되 각각의 transport 상한 안에서 chunk/page한다.
- `git.stage`/`unstage`는 저장·conflict 모델이 안정된 후 별도 write capability로 추가한다. **이 항목은 웹 브리지
  method에 대한 것이고 그대로 유효하다.** 도크(native chrome)의 stage/unstage/commit/fetch는 브리지를 거치지 않으며
  2026-08-14 결정으로 구현에 들어갔다 — 그 명령들의 안전 계약은 [소스 컨트롤 쓰기·원격](editor-surface-dock-write.md)이
  단일 출처다. **이 절(§6)의 읽기 전용 규칙은 읽기 명령에만 걸린다** — 쓰기는 index 잠금·hook·stderr 처리가 반대이며,
  그 차이를 그 문서 §1의 표가 명령 종류별로 고정한다.
- `git discard`는 파괴적이고 복구 의미가 달라 초기 roadmap에서 제외한다. 후속으로 하더라도 명시 확인·복구 경로를 별도 설계한다.

상한은 raw blob뿐 아니라 UTF-8 decode와 JSON escape 뒤 전송 bytes, 파일 수, hunk 수, line length를 각각 센다. 압축/escape 전 크기만 검사해 메모리 증폭을 허용하지 않는다.

**git 읽기 승인은 workspace root 승인에 포함된다(§10.4 결정).** 탐색기로 연 폴더는 사용자가 이미 고른 root이므로 그 안의
git 읽기를 위해 **사용자에게 다시 묻지 않는다**. 읽기 범위는 그 root 아래로 제한되고, root 밖 저장소를 읽으려면 그 root를
먼저 열어야 한다. **`EditorGrant.git_read` 플래그 자체는 그대로다**(§3.1·§3.2) — 그것은 사용자 확인 절차가 아니라 *웹
브리지가 넘는 경계*이고, diff Term과 md 뷰어 Term을 가르는 수단이다. 바뀌는 것은 그 플래그를 **root 승인에서 파생시킨다**는
점뿐이다. **쓰기(stage/unstage/discard)는 끝까지 별도 capability**다(§10.14).

Git 의미와 실행 안전도 E1 전에 고정한다.

- 비교 기준을 `HEAD↔index`, `index↔worktree`, `HEAD↔worktree`로 명시하고 staged/unstaged/untracked를 한 상태로 뭉개지 않는다.
- rename/copy, type change, mode-only change, symlink blob, deleted file, unmerged conflict(stage 1/2/3), submodule gitlink, empty/unborn repository를 typed status로 표현한다.
- `.git` directory뿐 아니라 worktree의 `.git` file과 bare/unborn 상태를 처리한다. 현재 sidebar branch 탐색의 best-effort 구현을 diff root 탐색에 재사용하지 않는다.
- `GitAdapter`는 shell이나 사용자 alias를 거치지 않고 승인된 git executable을 argv로 직접 실행한다. executable path/version을 기록하고 PATH hijack, pager/editor prompt, credential/network 접근이 없는 read-only 명령만 `git_read`로 허용한다.
- **실행 파일 결정**: 고정 경로 하나를 박지 않는다 — `/usr/bin/git`만 쓰면 homebrew·수동 설치 git을 쓰는 기기에서 사용자가
  셸에서 쓰는 것과 **다른 git**을 돌리게 된다. PATH 항목 → 통상 설치 위치 순으로 후보를 훑어 **실행 가능한 정규 파일 하나를
  절대경로로 확정**하고, 그 절대경로를 argv[0]로 실행한다. PATH 탐색은 후보를 고를 때만 쓰고 **exec에는 절대 쓰지 않는다**
  (`execvp`·셸 경유 없음 = PATH hijack 차단은 유지). 상대경로·빈 PATH 항목은 후보에서 배제한다(앱 cwd의 `git`을 실행하지
  않는다). 후보가 하나도 없으면 **실행을 시도하지 않고** git 미설치로 표시한다(§3.5).
- **macOS shim 예외**: `/usr/bin/git`은 진짜 git이 아니라 개발자 도구 shim이라, 도구가 없는 기기에서 실행하면 git이 도는 대신
  설치 모달이 뜬다. 파일 목록을 보려던 조작이 시스템 설치 창을 띄우는 건 사용자가 시킨 적 없는 일이므로, 도구가 실제로 있다는
  증거(명령행 도구·Xcode 툴체인의 git이 실행 가능)가 없으면 이 경로는 후보에서 뺀다.
- read-only diff 호출은 repository config가 외부 프로세스를 실행하지 못하도록 external diff/textconv/pager와 interactive prompt를 명시적으로 끈다. config·attributes·filter가 실행되는 각 명령을 adversarial repo fixture로 확인한다.
- git stderr에는 path/user/repo 정보가 있으므로 raw로 page/trace에 전달하지 않는다.
- **루트 밖 접근은 세 겹으로 막는다(2026-08-01).** ⑴ **구조**: 브리지 `diff.open`은 경로 인자를 받지 않는다 — 무엇을
  읽을지는 그 Term의 entry가 정하므로 웹이 대상을 고를 수 없다(가장 강한 방어이고, 나머지 둘은 **우리 자신의 버그와
  이상한 git 출력**에 대한 심층 방어다). ⑵ **문자열**: 저장소 루트 기준 상대경로만 받는다(`session.repo_path` —
  절대경로·`..`/`.` 세그먼트·빈 세그먼트·NUL 거부). ⑶ **열기**: 작업트리 파일은 루트에서 시작해 경로 요소마다
  `O_NOFOLLOW`로 내려간다 — 마지막 요소만 막으면 중간 디렉터리가 링크일 때 밖이 열린다(실제 링크가 든 저장소로 확인).

  **왜 이 경계를 두는가**: diff는 남의 코드를 보려고 만든 기능이라 **적대적일 수 있는 저장소를 여는 것이 정상 사용**
  이고, 읽은 내용은 신뢰 origin 웹뷰로 들어간다(마크다운 sanitizer 우회 같은 결함이 브리지 호출로 이어질 수 있는
  자리다 — §3.1). 사용자에게 무엇을 더 묻는 장치가 아니다(§10.4에서 git 읽기 승인은 root 승인에 포함됐다) —
  **우리 코드의 사고 반경**을 사용자가 연 폴더로 묶는 장치다. 참고로 VS Code·Zed는 이런 읽기 경계를 두지 않는다
  (그쪽 경계는 실행 신뢰다) — 우리가 다른 이유는 본문이 웹뷰에서 그려지기 때문이다.
- 이후 stage/unstage는 clean/smudge filter, index lock, partial hunk stale context를 별도 보안·CAS 문제로 다룬다.

### 6.1 에이전트 턴 diff (agent-turn base)

git 기준(HEAD/index/worktree) 외에 **"에이전트가 방금 바꾼 것"**을 diff base로 제공한다. 이는 git 개념이 아니라 **턴 경계 스냅샷**이 필요하다. Codex가 "Last turn"을 쉽게 하는 건 자기가 에이전트 런타임이라서인데, **maru는 에이전트를 소유하지 않고도** [agent_transcript.zig](../src/session/agent_transcript.zig)로 **claude·codex 양쪽 세션 transcript를 이미 파싱**해 턴 경계(working/idle/interrupted)를 안다. 따라서 maru의 turn-base는 **호스팅하는 아무 에이전트에나** 적용되는, Codex보다 넓은 기능이 될 수 있다.

**검증된 토대(실측):**

- **턴 인식은 이미 있다(프로덕션).** `agent_transcript.zig`의 `parseClaudeTail`/`parseCodexTail`이 `AgentState{running, idle, interrupted, unknown}`를 내고, `agent_session.zig`가 상태줄·idle 알림에 쓴다. working→idle 전이 = "턴 완료" 감지는 그대로 얻는다.
- **턴 스냅샷 메커니즘도 실증됨.** `git stash`가 쓰는 기법 — 임시 index로 `GIT_INDEX_FILE=… git read-tree HEAD && git add -A && git write-tree` → tree OID 하나(변경 blob만 기록·값쌈). 이후 `git diff <tree>`가 그 턴 이후 변경. **실제 index·작업트리 무변형**을 별도 fixture로 확인했다. tree OID는 git 히스토리 무관 content 스냅샷이라 중간 commit/rebase가 있어도 유효.

**신규 구현 필요(정직 — "공짜 재사용"이 아니다):**

- **⚠️ 현행 파서는 tail(끝 64KB)만 읽어 "현재 상태 하나"만 낸다** — 성능상 전체를 안 읽는 게 설계 의도(agent_session.zig `tail_window`/`tail_cap`). 따라서 **턴 타임라인(1턴 전·2턴 전…)은 전체 transcript를 파싱해 턴을 열거하는 신규 코드가 필요**하다. 단 jsonl은 모든 턴이 쌓인 append-only 로그라 **데이터는 이미 있다**(데이터 부재가 아니라 코드 부재).
- **턴 경계에서 스냅샷 캡처 배관** — 전이 감지는 폴링으로 있으나 "그 순간 write-tree"는 신규.
- **스냅샷 = 턴별 ring buffer** → "마지막 턴"뿐 아니라 N턴 전·임의 턴·범위가 같은 메커니즘(UI는 턴 타임라인 스크러버). 각 스냅샷을 전체-파싱으로 얻은 턴 identity와 짝짓는다.

**경계·정직:**

- **스냅샷 방식 — ②로 결정됐다**(2026-08-23, [에이전트 턴 변경분](agent-turn-changes.md) §4.4). 선택지는 ① `git write-tree`(전체 트리) vs ② 에이전트가 만진 파일만(훅 편집 경로/FSEvents로 좁힘)이었고, **①을 «값쌈»으로 적은 이 줄이 근거 없는 추정이었다** — 재보니 이 저장소에서 0.49초(warm, 추적 1,280 파일)라 도구 단위 귀속을 감당하지 못한다(같은 문서 §2.6). 게다가 ①은 작업트리 전체라 같은 폴더의 다른 세션·사용자 편집이 원리적으로 섞인다. ②는 파일 하나 3 ms이고 훅 이벤트에서 나오므로 처음부터 세션별이다. **P5로 구현된 ①(임시 index + `write-tree`)은 에이전트 턴 경로에서 걷어낸다** — 임시 index를 repo 밖에 두던 규율(repo 안에 두면 그 파일이 diff에 잡힌다 — fixture 확인)도 그 경로와 함께 사라진다.
- (a) maru가 그 순간 transcript를 추적 중이어야 스냅샷이 찍힌다(상시 추적하나 캡처 배관은 신규). (b) "턴"=한 assistant 응답 단위라 그 안의 여러 편집이 한 turn diff로 묶인다(Codex "Last turn"과 동형). (c) 보관 개수·세션 경계·저장 위치는 결정 사항.
- **실현성 판정**: showstopper가 될 뻔한 두 관문(에이전트 턴 인식·스냅샷 안전성)이 실측으로 닫혔으므로 **불확실한 연구가 아니라 평범한 구현**이다.
- 이 base는 **read 전용**이라 `git_read`와 무관한 별도 위험이 없다(스냅샷 캡처는 write-tree/파일 read뿐, 작업트리 변형 없음). 다만 tree OID 캡처가 index를 건드리지 않도록 **임시 index**(`GIT_INDEX_FILE`)로 격리한다.

**결정(2026-08-01, §10.11 재결정)**: E1 안에서 구현한다. 스냅샷은 **①write-tree**이고, 보관은 ~~저장소당~~ 링 8개다.

**개정(2026-08-23, 사용자 결정) — 링의 소유자는 «세션»이다.** 초판은 «저장소당 링 8개»였고 저장소가 바뀌면 링을 버렸다. **실사용에서 그 결정이 기능을 무력화한다.**

`repoRootFor`는 `.git`이 디렉터리든 **파일(worktree)이든 존재만 보므로** 워크트리 루트가 곧 저장소 루트다. 그런데 사용자는 **세션마다 워크트리를 판다** — 그러면 세션을 옮길 때마다 저장소가 바뀌고 링이 통째로 버려진다. 워크트리 A에서 턴을 쌓다가 B로 가면 A의 히스토리가 사라지고, 다시 A로 오면 B의 것이 사라진다. **오가며 일하면 목록이 늘 한두 줄이다.**

| | 초판(저장소당) | 개정(세션당) |
| --- | --- | --- |
| 링 소유 | 창 하나에 저장소 하나 | **Term(세션)마다 하나** |
| 워크트리 이동 | 링을 **버린다** | 무관 — 각 세션이 자기 것을 계속 든다 |
| 같은 폴더에 세션 둘 | 한 링에 섞인다 | 애초에 안 섞인다 |
| 저장소 전환 | 전역으로 링을 비운다 | **그 세션의 링만** 비운다 |

**세션이 턴의 주체다.** 턴을 만드는 것은 에이전트이고 에이전트는 세션에 붙어 있다. 링을 저장소에 매달면 «누가 한 일인가»를 사후에 되찾아야 하지만, 세션에 매달면 그 물음이 생기지 않는다.

**구조 — 키는 «provider 세션 id» 하나다**(2026-08-23 2차 검토). 링을 Term에 매달면 키가 둘이 된다: 살아 있는 동안은 `surface_id`, 영속할 때는 세션 id. 그 이원성을 **유지할 이유가 없다.**

```
AppSession:  turn_rings: <세션 id> → Ring     ← 단일 키
Term:        아무것도 안 가진다 — 자기 신원을 조회할 뿐
```

**신원을 어디서 얻는가가 이 결정의 전부다.** 실측(2026-08-23)으로 두 경로의 성질이 갈렸다.

| | 훅 모드 | 관측 모드 |
| --- | --- | --- |
| 경로 | **모든 훅 payload에 `session_id`가 실린다** — `SessionStart`·`UserPromptSubmit`·`PreToolUse`·`PostToolUse`·**`Stop`** | 에이전트의 **자식·손자 프로세스 env**(claude `CLAUDE_CODE_SESSION_ID`, codex `CODEX_THREAD_ID`) |
| 확실한가 | **그렇다** — 턴 경계 신호인 `Stop` 자체가 신원을 실어 오므로, 스냅샷을 찍는 그 순간 신원이 손에 있다 | **아니다** — 자식은 **도구 실행 중에만** 살아 있고 폴링은 1초(`transcript_poll_interval_ms`)다. `Read`·`Edit`·짧은 `Bash`는 그 사이에 뜨고 사라져 **대부분 놓친다** |

**그래서 에이전트 턴 기능은 «훅 모드 전용»이다**(2026-08-23 사용자 결정). 관측 모드에서는 목록이 빈다 — 오류가 아니라 **신원을 확실히 알 수 없으므로 아무것도 말하지 않는 것**이다. `agent_transcript`가 이미 같은 규율을 쓴다: 신원을 못 얻으면 대화를 안 보여준다, 추측으로 틀린 것을 보여주느니 비우는 편이 낫다.

claude statusline 파일은 보조 경로였으나 **제거 계획**이고([훅 통합 계획](plans/agent-hooks.md)), 그 근거가 «`SessionStart`가 그 역할의 상위집합»이라 이 결론과 같은 방향이다. **codex에는 그 폴백이 애초에 없다**(claude 전용).

키를 하나로 두면 아래가 **함께** 풀린다.

| | Term 소유(이원) | 세션 id 맵(단일) |
| --- | --- | --- |
| 한 터미널에서 에이전트를 갈아탐 | 링이 섞여 비워야 한다 | **키가 다르니 자동으로 갈린다** |
| 앱 재시작(‘surface_id’ 재발급) | 못 찾는다 | **같은 키로 그대로** |
| `--resume`(Term은 새것) | 빈 링 | **같은 세션 id → 그대로 이어진다** |
| 영속화 | 키를 따로 정해야 한다 | **키가 이미 그것** |

기존 규율과도 일관된다 — `agent_transcript`가 이미 «신원으로만 고른다, 추측하지 않는다»이고 신원을 못 얻으면 아무것도 보여주지 않는다. 링도 같다: **신원 없는 세션은 링이 없다.**

새로 생기는 규율은 하나다 — **맵 수명 상한.** 세션이 끝나도 링이 남으므로 최근 N개 세션으로 끊는다(링 자체의 8개 상한과 별개 축이다).

저장소 축은 그대로 세션 안에 남는다: 한 세션이 `cd`로 저장소를 옮기면 **그 세션의 링만** 비운다.

**수명과 한계**: 링은 Term이 아니라 맵이 소유하므로 **탭을 닫아도 그 세션 링은 남는다**(맵 상한에 밀려날 때까지). 다만 현행은 그 맵이 메모리에 있어 **앱을 끄면 사라진다** — `--resume`으로 같은 세션을 되살려도 그 실행에서는 링이 비어 있다. 그 복원은 이 절의 범위가 아니다: **세션 id**(`CLAUDE_CODE_SESSION_ID` / `CODEX_THREAD_ID` — 확보 경로는 [agent_transcript.zig](../src/session/agent_transcript.zig)에 이미 있다)를 키로 캐시에 영속화하면 성립하고, 그때 저장 대상은 tree OID가 아니라 **캡처본**이어야 한다([에이전트 턴 변경분](agent-turn-changes.md) §4.4) — 참조 없는 tree는 `git gc`가 수거해 나중에 객체가 없을 수 있다.

화면이 이 링을 어떻게 그리는지는 [§3.5.4](editor-surface-dock.md)가 소유한다.

**⚠️ `--resume`이 히스토리를 되살리지 않는다(사용자 질문 2026-08-23).** `--resume`은 **provider의 대화 맥락**을 잇는 것이고 우리 링과는 별개다. 되살릴 수 있는 것과 없는 것을 가른다.

| 그 턴이 돌 때 | 복원 |
| --- | --- |
| maru가 떠 있었고 **영속화도 했다면** | 세션 id로 되찾을 수 있다(후속) |
| maru가 떠 있었지만 영속화 전(현행) | ❌ 앱을 끄면 링이 사라진다 |
| **maru 없이 돌았다면** | ❌ 스냅샷을 찍은 적이 없다 |

세 번째가 핵심이다. resume은 «이미 실행된 결과»를 잇는데, 그 과거 턴의 작업트리를 **우리가 관측하지 않았다면 어디에도 없다.** tree를 찍은 적이 없고, 찍었더라도 참조가 없어 `git gc` 대상이다(A4).

메울 길이 하나 있긴 하다 — Claude transcript의 `toolUseResult{filePath, originalFile, structuredPatch}`에 그때의 before/after가 실제로 들어 있다(실측 [§2.2](agent-turn-changes.md)). 다만 그것은 [§4.1](agent-turn-changes.md)이 «provider 기록으로 최종 상태를 재생하지 않는다»로 금지한 영역과 겹친다. «지금 파일이 이렇다»가 아니라 «그때 이런 일이 있었다»를 그리는 것이라 경계가 다르지만, **별도 결정 없이 하지 않는다.**

**실측으로 닫혔다(2026-08-23) — 양쪽 다 같은 세션 id를 유지한다.** 격리 홈에 훅을 걸고 1차 실행 뒤 재개해 `SessionStart` 의 `session_id` 를 대조했다.

| | 1차 | resume | 같은가 | `source` |
| --- | --- | --- | --- | --- |
| Codex (`codex exec resume <id>`) | `01a02ec3…ed94` | `01a02ec3…ed94` | ✅ | `resume` |
| Claude (`claude -p --resume <id>`) | `52841062…9901` | `52841062…9901` | ✅ | `resume` |

Codex 는 `transcript_path` 까지 동일했다. `source` 가 `startup`/`resume` 으로 갈리므로 **재개인지도 payload 하나로 안다.** Claude 쪽은 격리 홈이라 로그인이 없어 모델 호출은 실패했지만(`Not logged in`), 세션 신원은 세션 생성 시점에 정해지므로 이 물음에는 답이 된다.

즉 **세션 id 를 키로 삼는 영속화가 성립한다.** 남은 것은 «무엇을 저장하는가» 이고, 그 답은 tree OID 가 아니라 캡처본이다(위 문단).

**구현 계약(실측으로 확인 — 2026-08-01):**

- **턴 경계 = `running → idle`.** `blocked`(사용자에게 묻는 중)는 완료가 아니다 — 답하면 같은 턴이 이어지므로,
  여기서 찍으면 "마지막 턴"이 "마지막 질문 이후"라는 다른 뜻이 된다. `unknown`도 아니다(화면을 못 읽는 상태라
  "안 돈다"가 아니라 "모른다"이고, 그걸 턴 끝으로 삼으면 기준이 턴 중간으로 어긋난다).
- **스냅샷은 임시 index로만 돈다**: `read-tree HEAD` → `add -A` → `write-tree`를 `GIT_INDEX_FILE`을 걸어 실행한다.
  실측으로 **진짜 index·작업트리가 안 바뀜**을 확인했다(`.M`·`? b.txt` 그대로). 상속 환경의 `GIT_INDEX_FILE`은
  **항상 버린다** — 남기면 스냅샷이 아닌 명령까지 남의 index에 쓴다.
- **임시 index는 저장소 밖**(`~/.cache/maru/turn-index-<창>`)에 둔다. 안에 두면 그 파일 자체가 `add -A`에 잡혀
  스냅샷이 자기를 포함한다. 창마다 다른 파일을 쓴다(같은 파일을 두 창이 쓰면 한쪽 스냅샷이 다른 쪽 작업트리를 담는다).
  - **수명**(2026-09-15 추가): 이름이 창의 포인터 주소라 **다음 실행은 그 파일을 재사용하지 않는다** — 초판의
    「종료 시 남아도 무해하다」는 파일 하나에는 맞았고 쌓임에는 틀렸다(실측: 8월 1일부터 6,123개, 최근 7일 ≈207개/일,
    지우는 자리 없음). 규칙은 [`turn_index_cache.zig`](../src/platform/macos/turn_index_cache.zig)가 든다: 창이
    닫히면 `AppSession.deinit`이 그 창의 파일을 지우고, 크래시로 남은 것은 스냅샷 워커가 **프로세스당 한 번**
    같은 디렉터리의 `turn-index-*` 중 mtime 7일 넘은 것을 쓸어 낸다(메인 스레드가 아닌 이유: 실측 6,127항목·4,678개
    삭제에 Debug 176 ms·ReleaseFast 143 ms — 프레임에 들어가면 안 된다). 살아 있는 창의 파일을 지워도 안전하다 — `read-tree`가 없으면 만들고 매번
    덮어쓰므로 잃는 것은 첫 스냅샷 비용(292 ms) 한 번이다. 접두가 다른 이름(`terminfo`·`remote-view` 등 같은
    디렉터리의 다른 캐시)은 건드리지 않는다. 남는 창: 워커가 `add -A` 중인 채로 창을 닫으면 git 이 잠금을 이름으로
    되돌려 파일이 다시 생길 수 있다(수백 ms 창) — 그것은 스윕 몫이다. 디렉터리(`~/.cache/maru`)는 `turnIndexPath`가
    **부모까지** 만든다 — 한 단계 `mkdir`이던 때는 `~/.cache`가 없는 계정에서 조용히 실패해 스냅샷이 안 찍혔다(제품에선
    terminfo 캐시가 먼저 만들어 가려져 있었고, 픽스처 HOME에서 드러났다).
- **비용**: 첫 스냅샷 292 ms, 임시 index를 재사용하면 **24 ms**(index 64 KB). 매 턴 돌려도 되는 값이다.
- **비교도 임시 index로** 한다: 비교 시점의 작업트리를 다시 반영한 뒤 `diff --cached <tree>`로 본다 — 작업트리와
  직접 비교하면 추적되지 않은 파일이 빠진다(실측).
- **같은 tree가 연달아 오면 링에 안 넣는다.** 파일을 안 건드린 턴까지 쌓으면 "마지막 턴"이 빈 비교가 된다.
- **저장소가 바뀌면 그 세션의 링을 비운다**(2026-08-23 개정 — 초판은 전역이었다). 다른 저장소의 tree로 비교하면 전부 삭제로 보인다는 이유는 그대로이고, 범위만 세션으로 좁아진다.
- ~~화면에서는 **다섯 번째 섹션**("에이전트가 방금 바꾼 것")이고, 행 클릭 시 `스냅샷 tree ↔ 작업트리`다.~~
  **개정(2026-08-14)**: 도크 2판에서 이 base는 섹션이 아니라 **에이전트 탭의 턴 타임라인**이 소유한다
  ([§3.5.4](editor-surface-dock.md)). 항목이 턴이므로 기준도 `latest ↔ 작업트리` 하나가 아니라 **스냅샷 두 개
  사이**(`[K+1] ↔ [K]`)이고, 그 변경이 "턴이 끝나는 순간 목록이 비는" 현행 결함을 함께 고친다.

**후속 절의 소유**(2026-08-20): 이 절이 정한 턴 경계의 의미·스냅샷 메커니즘·링 정책·화면 소유는 여기가
계속 단일 출처다. 그 위에 얹는 넷 — ⑴ 턴 경계를 **provider 훅**으로 잡는 것(화면 관측은 폴백), ⑵ 어느 파일이
**에이전트 도구로** 바뀌었는지 확정하는 것, ⑶ **셸 편집 사각지대**의 정직한 표시, ⑷ 스냅샷 tree의 **`gc`
생존(ref 고정)** — 은 [에이전트 턴 변경분](agent-turn-changes.md)이 소유한다. 훅 payload와 셸 사각지대는 양
provider 실측으로 확인했다(그 문서 §2).

## 7. 빌드·에디터 엔진·CSP gate

### 7.1 툴체인

- self-host asset만 사용하고 CDN은 금지한다.
- **웹 스택은 file-panel을 그대로 따른다 — 현재 React + Tailwind + shadcn/ui다**([file-panel-web-stack.md](file-panel-web-stack.md) §2.1,
  2026-07-29 사용자 결정). 이 문서 초판의 "UI 프레임워크를 도입하지 않는다(vanilla TS)"는 그 결정으로 **무효**다. 단
  **도크 변경 목록은 애초에 웹이 아니라 GPU chrome**이므로(§3) 이 결정의 영향 범위는 diff 본문 화면뿐이다. CM6·remark류는
  프레임워크가 아니라 **DOM 마운트 라이브러리**라 이 결정과 직교하며, 편집기를 React 컴포넌트로 다시 쓰지 않는다.
- **에디터 엔진 = 네이티브 등폭 GPU 뷰(2026-08-09 개정, §1.1).** diff 본문에 CM6·`@codemirror/merge`를 쓰지 않으므로 **이 절의
  editor/diff 번들 증분은 0이다.** 아래 세 항목은 개정 전 계획이며, **마크다운 소스·리치 편집이 계속 쓰는 CM6 스택 자체는
  유효**하다(file-panel 소유). 즉 웹 번들은 유지되지만 editor가 거기에 더하는 것이 없다.
  - ~~에디터 엔진 = CodeMirror 6 (§1.1a 확정, 제품 출하 중). git diff는 `@codemirror/merge` `MergeView`/`unifiedMergeView`로
    구현한다. CM6는 file-panel 소스 모드로 이미 제품에서 돌고 있으므로(§2) editor/diff는 그 스택에 `@codemirror/merge`만
    더한다(별도 Monaco 엔진·별도 번들 없음).~~
  - ~~CM6는 필요한 lang/merge/theme extension만 import하고, output asset을 검증한다.~~ (Monaco의 `editor.api`/언어
    contribution/worker 배선·barrel 회피가 무의미하다는 서술은 엔진 개정 뒤에도 유효하다 — Monaco는 어느 쪽으로도 채택되지 않는다.)
  - ~~worker. CM6 MergeView diff는 워커가 없다(§1.1a 실측). 향후 LSP/무거운 계산에 워커를 붙이면…~~ **네이티브 경로에서 웹 워커
    개념은 적용되지 않는다.** LSP·무거운 계산의 스레딩은 [io-render-threading.md](io-render-threading.md) 규율을 따른다.
  - ~~zntc pin은 `0.1.4`로 이미 상향됐고 CM6가 번들된다(§2). editor가 더할 것은 `@codemirror/merge` 하나이며…~~ **editor가 더할
    web 의존은 없다.** zntc pin은 file-panel의 마크다운 스택 사정으로만 움직인다.

JS toolchain(zntc/`web/` Bun workspace)은 **FP2로 이미 도입 완료**됐으므로 editor는 툴체인을 새로 세우지 않는다(증분 = CM6 lang/merge extension + zntc pin 상향). bundle/RSS 예산 측정은 §7.4·§9에서 CM6 기준으로 확인한다.

### 7.2 CSP

`script-src 'unsafe-eval'`이나 remote source는 열지 않는다.

**결정은 이미 닫혀 있다(FP12b, 2026-07-22).** app origin은 `style-src 'self' 'unsafe-inline'`, render origin은 hash 핀이다
(§2). 그 완화의 이유가 바로 CM6 style-mod 주입이고, **MergeView도 같은 app origin에 마운트되므로 추가 CSP 작업이 없다.**

**왜 `'self'`나 hash로는 안 되는지**를 실측으로 남긴다(WKWebView, 동일 문서에서 `style-src`만 바꿔 측정 — 2026-07-31).

| `style-src` | 마크업 `<style>` | JS 생성 `<style>`+`textContent` | CSSOM `insertRule` | `style=` 속성 |
|---|---|---|---|---|
| (CSP 없음) | 적용 | 적용 | 적용 | 적용 |
| `'self'` | **차단** | **차단** | **차단**(`sheet`이 `null`) | **차단** |
| `'unsafe-inline'` | 적용 | 적용 | 적용 | 적용 |

`'self'` 같은 소스 표현식은 *외부* 스타일시트 로드에만 적용되고 인라인은 전혀 허용하지 않는다. CSSOM 우회도 통하지 않는다 —
`<style>` 자체가 차단되면 `sheet`이 `null`이라 `insertRule`을 부를 대상이 없다. style-mod는 문서 루트에서
`<style>`+`textContent` 경로를 타므로(`adoptedStyleSheets`는 ShadowRoot일 때만) hash 핀으로도 고정할 수 없다(내용이 런타임에
조립된다). FP12b의 결론과 같고, 이 표는 그 결론을 재확인한 기록이다.

**editor가 지킬 불변식 둘.**

1. **render origin의 hash 핀을 건드리지 않는다.** MergeView·diff 스타일이 격리 렌더 문서로 새면 sanitizer 우회 시 style 주입
   벡터가 열린다. diff는 신뢰 shell(app origin)에서만 그린다.
2. **`'unsafe-inline'`을 다른 origin으로 넓히지 않는다.** browser 패널·읽기 뷰는 그대로 둔다.

남은 확인은 CSP가 아니라 **MergeView가 app origin 밖으로 스타일을 내보내지 않는지**이며, E0.5A에서 함께 본다.

### 7.3 필수 semantic oracle

각 프런트 빌드의 자동 gate는 다음이다.

1. 산출물 재파싱과 asset/worker 누락·404 검사
2. module evaluation과 CSP violation 0 검사
3. CM6 semantic probe: 문서 text, 구문 highlight, MergeView diff chunk/문자 하이라이트, 진단 marker(있으면)
4. request/result 크기와 worker/process cleanup 검사
5. **도크 소스 컨트롤 뷰(§3.5)는 이 gate 밖이다** — GPU chrome이라 웹 oracle이 아니라 chrome 검증 경로(레이아웃 순수 계산
   단위 테스트 + 헤드리스 스크린샷)를 쓴다. 섹션 접힘·행 말줄임·빈 상태·개수 0 섹션 숨김이 그 대상이다.

Vite는 개발/비교 기준일 뿐 제품 runtime에 포함되지 않는다. Chromium도 제품에 추가하지 않는다. zntc↔Vite pixel 1:1 비교는 릴리스 qualification이나 디버그 artifact로만 사용하며 모든 PR의 필수 gate로 두지 않는다.

### 7.4 제품 WKWebView gate

Phase 0.5A 종료 조건은 실제 Maru `WKWebView`, `maru-app://`, editor CSP, 제품 asset resolver로 다음을 자동/수동 artifact와 함께 통과하는 것이다.

- editor text가 non-zero layout으로 실제 표시되고 screenshot에 포함됨
- caret/selection, ASCII insert/delete, undo/redo
- 한글 조합 중 preedit, 완성, NFD 입력 fixture, caret 이동, backspace/delete
- paste/copy, find, `Cmd+S`, Maru 전역 shortcut과 CM6 shortcut 충돌, first-responder 이동
- resize, backing scale, theme 전환, hide/show와 tab/window 이동 뒤 model·selection 보존
- diff decoration, marker, syntax token (CM6 MergeView는 워커가 없다(§7.1) — 워커 검증은 워커를 도입하는 시점에 이 목록에 복귀)
- page-world editor bridge allowlist, markdown/browser에서 bridge 부재
- CSP violation/console error/404 0, close/reload/crash 후 worker와 pending request 정리

E0.5A PR은 계획 명령 `mise run test-macos-editor-smoke`와 display opt-in `mise run macos-editor-smoke`를 실제 `.mise.toml`/development-commands에 추가한다. artifact는 `zig-out/maru-macos-editor-smoke/` 아래 최소 `editor.summary.txt`, `editor-dom.json`, `editor-snapshot.png`를 남긴다. summary는 engine/build identifier, CSP violations, console errors, worker count, text/caret/edit/IME/cleanup 결과를 machine-readable key로 기록한다. DOM artifact는 크기·role·상태만 담고 source text는 넣지 않으며, screenshot은 저장소의 synthetic fixture만 사용한다. 기존 Metal PPM은 WKWebView pixel을 포함하지 않으므로 WebKit `takeSnapshot` 또는 동등한 WKWebView snapshot 경로를 사용한다.

IME는 synthetic JS/AppKit event만으로 통과 처리하지 않는다. 자동 하니스는 DOM/model 상태를 고정하고, 종료 gate에는 실제 macOS 한글 입력기로 preedit→완성→caret→backspace를 수행한 수동 summary를 함께 요구한다.

**E0.5A 실측 결과(2026-07-31, 이 저장소·Apple Silicon).** `mise run test-macos-editor-smoke`가 제품 스킴 핸들러
(`MaruAppSchemeHandler`)·제품 CSP·실제 `WKWebView`로 하니스를 로드해 남긴 값이다.

| 항목 | 결과 |
| --- | --- |
| MergeView·unifiedMergeView 표시 | non-zero layout으로 렌더(스크린샷에 좌우 비교·gutter·Accept/Reject 확인) |
| chunk·마커 | split 3 · unified 3, gutter 마커 존재 |
| accept/reject | accept 후 chunk 3→2, reject가 해당 구간을 원본으로 되돌림 |
| CSP 위반 · console 오류 | **0 · 0** |
| CSP 실제 적용 확인 | `eval` 차단 관측(`script-src|eval`) — 위반 0이 헤더 부재 때문이 아님을 증명 |
| MergeView 스타일 유출 | 없음(모든 `<style>`이 하니스 문서 소유, iframe 0) |
| web content 프로세스 RSS | 1개 **45.7 MB** · 2개 **91.1 MB** · 4개 **182.4 MB**(정확히 선형) |
| 유휴 CPU(화면 밖) | 1·2·4개 모두 **0%** |
| 닫은 뒤 회수 | **0.6~0.7초**에 프로세스·메모리 전부 회수(잔존 0) |

### WebContent 자원 귀속과 회수 판정

`tests/macos_editor_resources.swift`의 `EditorResourceProbe`는 각 측정 뷰의 실제 WebContent PID와
Darwin `proc_pidinfo(PROC_PIDTBSDINFO)`의 시작 시각을 함께 식별자로 사용한다. 같은 시기에 다른 앱이 만든
프로세스를 포함하지 않으며, 동일 PID가 재사용돼도 다른 시작 시각이면 이전 뷰의 잔존으로 세지 않는다.
RSS·유휴 CPU도 이 식별자 집합에 속한 프로세스만 집계한다. 독립 configuration을 사용하되 프로세스 수가
뷰 수와 같다고 가정하지 않고 실제 중복 없는 식별자 수를 기록한다.

공개 WKWebView API는 WebContent PID를 제공하지 않아 **테스트 바이너리에서만** 진단 getter
`_webProcessIdentifier`를 지원 여부 확인 후 사용한다. 제품 앱에는 이 helper를 링크하지 않는다.
getter·시작 시각·통계를 관측하지 못하거나 측정 중 대상 프로세스가 바뀌면 `resource_measure_error`로 실패한다.
이 경우 시스템 전체 신규 PID 집합으로 폴백하거나 실패를 회수 0개로 바꾸지 않는다. OS 업데이트로 진단 getter가
사라지면 gate의 관측 방법을 갱신해야 하며, 지원하지 않는 환경을 통과로 처리하지 않는다.

닫은 뒤 `reclaim`은 monotonic 시계와 기존 대기 한도를 사용한다. 한도를 넘긴 회차는 이후 프로세스가 사라져도
timeout으로 판정한다. summary의 `owned_processes_1_view/2_view/4_view`·`remaining_owned_processes`는
`PID:시작초:시작마이크로초` 형식이며, 회수 시간·RSS·오류를 함께 보존한다. CI는 실패한 실행과 재실행의
artifact 이름을 `github.run_attempt`로 구분해 최초 실패 기록을 덮어쓰지 않는다.

`mise run test-macos-editor-resources`는 실제 독립 WKWebView를 측정 전·측정 중·첫 표본 후 생성하거나
먼저 종료하는 경우를 대조한다. 대상 뷰를 실제로 보유하는 대조군은 잔존 1개와 timeout으로 실패해야 한다.
PID 재사용·없는 getter·잘못된 CPU 값도 별도 검사한다. 산출물은 `zig-out/editor-webcontent-attribution/`에
있으며 정상 정리 후 별도 WebContent 식별자가 사라졌는지도 확인한다. 이는 재현 가능한 귀속 결함의 검증이고,
식별자가 기록되지 않았던 과거 CI 실패의 소유자를 소급 확정하는 근거는 아니다.

**과거 실측에서 배운 것 둘.**

- **선형 증가는 configuration을 뷰마다 새로 만든 결과다.** 하니스는 diff 파일 Term이 각자 패널인 제품 형태를 따라
  뷰마다 별도 `WKWebViewConfiguration`을 썼고, 당시 프로세스도 뷰당 하나였다(4개=4프로세스). diff를 여러 개 여는
  사용이 흔하면 E1에서 **process pool 공유 여부**를 별도로 정해야 한다 — 공유하면 메모리는 줄지만 격리가 약해진다.
- **"위반 0"은 그 자체로 근거가 아니다.** CSP 헤더가 빠져도 위반 수는 0이므로, 게이트는 모든 계측을 마친 뒤 반드시
  차단돼야 하는 동작을 일부러 시도해 CSP가 살아 있는지와 수집기가 동작하는지를 함께 확인하고, 아니면 초록을 주지 않는다.

**아직 닫히지 않은 것: 실제 한글 입력기 수동 확인.** 위 표는 자동 하니스 결과이고, 이 문서가 요구하는 대로 synthetic
이벤트만으로 IME를 통과 처리하지 않는다. preedit→완성→caret→backspace 수동 summary가 남아 있다.

이 gate는 이제 **CM6 MergeView 기준으로 좁혀진다.** Monaco 하니스의 RED는 엔진 교체로 무효가 됐고, **CM6 편집 경로는 file-panel
소스 모드로 제품 WebKit에서 이미 검증됐다**(§2 — 텍스트·caret·편집·한글 IME가 출하 중). 따라서 이 gate가 **처음** 검증하는 것은
`@codemirror/merge`의 MergeView/unifiedMergeView 렌더·chunk 마커·accept/reject 상호작용과 그 CSP 영향(§7.2)이다. MergeView가
예상 밖으로 막히면 대안(예: 자체 diff 렌더)을 같은 gate로 비교한다.

## 8. 포맷·린트·LSP

### 8.1 workspace tool execution

formatter/linter와 LSP는 모두 저장소의 config/plugin/binary를 실행할 수 있다. `tool_execute`가 없는 workspace에서는 자동 실행하지 않는다.

- **저장소(workspace) 단위 신뢰 하나** — LSP·포매터·린터·작업을 함께 덮는다. 서버·도구별로 묻지 않는다(2026-10-07 사용자 승인). 위험의 단위는 「저장소가 정한 코드가 사용자 권한으로 돈다」이고 도구별 허락은 묻는 횟수만 늘린다 — VS Code·JetBrains·Zed 와 같은 단위다
- **도크의 git 읽기도 같은 신뢰를 본다**(같은 표·같은 키·같은 거절 — 허용만 신뢰). 신뢰 전 저장소(원격(SSH) 저장소도 — 원격의 키는 목적지와 원격 실제 루트다; WT7b)의 읽기는 partial clone 의 지연 가져오기를 하지 않고(빠진 내용은 증감 없이 줄여 보인다), 저장소가 정의한 파일 필터와 submodule 안을 돌리지 않으며(전역 LFS 는 돈다 — WT6b-1b), 턴 스냅샷을 찍지 않는다. 도크 머리 줄이 신뢰 전임을 말하고, 누르면(또는 팔레트 「Source Control: Trust This Repository…」) 언어 서버와 같은 신뢰 시트가 뜬다(WT6b-2a). 원격은 목록이 저장소 루트와 원격 홈을 실어 온 뒤에 묻고(시트의 경로는 `목적지:경로`), 원격 홈 자체·그 위의 저장소는 묻지 않는다; 원격 감시자는 신뢰와 무관하게 신뢰 전 규칙이고, 원격 턴 스냅샷은 신뢰한 원격 저장소에서만 찍는다(WT7b·WT7c-2). 원격 쓰기도 같은 관문을 지난다 — 신뢰한 원격은 그 원격에서 실행하고, 신뢰 전이면 시트부터, 신뢰를 정할 수 없으면 터미널로 건넨다(WT7c-1; fetch·push·pull 은 늘 터미널). 신뢰 전 로컬 저장소의 **쓰기**(stage·unstage·commit·fetch — 저장소의 훅·서명·fsmonitor·필터·`credential.helper` 를 돌린다)도 실행하기 전에 그 시트를 띄우고, 허용하면 누른 쓰기를 이어 한다(커밋은 누른 순간의 메시지로; 취소·창이 포커스를 잃으면 버린다 — WT6b-2b-i). 신뢰가 바뀌면 도크를 다시 읽는다([계획](plans/workspace-trust.md) WT6b-1a, 2026-10-09 사용자 결정)
- 해결된 executable 표시
- 도구는 shell 없이 argv 로 실행한다(셸은 사용자 환경을 담는 데만 쓴다). canonical cwd=root. environment 는 **사용자 셸 환경에서 maru 내부·터미널 세션 변수를 뺀 것**이고 PATH 는 절대 경로 항목만이다(2026-10-07 사용자 승인). 사용자 셸 환경을 얻으려면 사용자의 셸 설정 파일을 실행한다 — 끄는 스위치 `lsp.shell-environment`(기본 켬 — 끄면 앱 환경 + 통상 설치 위치)를 둔다([계획](plans/workspace-trust.md#결정-2026-10-07), 2026-10-08 사용자 결정). 신뢰한 저장소의 서버는 그 저장소 루트로 `cd` 한 셸의 환경을 쓴다 — 셸 설정에 건 훅(direnv·mise·nix 등)이 그 저장소의 터미널과 같게 적용된다(끄는 스위치 `lsp.repository-environment`, 기본 켬; 신뢰 전 저장소는 홈에서 읽은 환경 — [계획](plans/workspace-trust.md) WT5b-2, 2026-10-11 사용자 결정). 최소화하지 않는 이유: 서버는 사용자 권한으로 돌아 환경을 줄여도 `~` 아래 파일을 그대로 읽고, 허용 목록은 기본값을 바꾼 툴체인 설정을 깨뜨린다. 격리가 필요해지면 OS 샌드박스의 일이다. 사용자가 고른 이름은 `lsp.environment-exclude`(쉼표로 가름, 끝 `*` 는 접두 — 앱 전역 하나)로 뺀다 — 서버를 띄울 때 거르고(셸을 다시 읽지 않는다, 떠 있는 서버는 다음 띄우기부터), 무엇이 넘어가는지는 팔레트 「Language Server: Show Environment Variable Names」가 이름만(값 없이) 목록 상자로 보이며 걸린 이름은 「제외됨」이다. 셸은 앱 환경의 `HOME` 에서 띄운다(`getpwuid` 로 고정하지 않는다 — 쓸 수 없는 `HOME` 일 때만 `getpwuid`). 셸 환경이 없을 때(스위치 끔·첫 실패)의 앱 환경은 PATH 를 줄이지 않는다(위생·제외 목록은 같다) — 터미널에서 띄운 앱이면 그 터미널 저장소의 direnv·venv PATH 가 섞일 수 있다([계획](plans/workspace-trust.md) WT5b-1, 2026-10-09 사용자 결정)
- timeout, stdout/stderr byte 상한, child/process-group 상한, cancellation/kill/reap
- config discovery 결과와 실제 executable/version을 사용자 및 trace에 노출 — config discovery 는 서버마다 읽는 자리(문서에서 가장 가까운 것·저장소 루트의 것)에 **있는** 저장소 설정 파일이다(LSP 에 「읽었다」는 표준이 없어 서버별 표로 찾는다). 신뢰 시트가 한 줄로(무엇을 읽고 실행하는지 — `build.zig` 처럼), 「Show Server Info」가 늘 보인다([계획](plans/workspace-trust.md) WT5b-3, 2026-10-11 사용자 결정)
- 포맷 결과는 곧바로 저장하지 않고 현재 revision에 대한 text edits로 반환
- tool이 root 밖 파일을 읽거나 쓰는 것을 OS 수준에서 sandbox하지 못하는 초기 버전의 한계를 확인 UX에 명시

포맷/린트를 “LSP보다 가볍다”는 이유로 보안 단계를 앞당기지 않는다. 필요성이 확인되면 저장 Phase 뒤 선택적으로 연다.

지금 코드와 이 계약 사이의 차이와 그것을 메우는 단계는 [워크스페이스 신뢰와 도구 환경 구현 계획](plans/workspace-trust.md)이 소유한다.

### 8.1a 언어 서버는 번들하지 않고 설치를 안내한다 (2026-08-10 사용자 결정)

**번들은 크기가 허락하지 않는다.** 실측: `Maru.app` 전체가 80MB인데 `rust-analyzer` 하나가 11MB(배포판에 따라 40~50MB)다. 서버 5~10개를 넣으면 앱이 2~5배가 되고, **사용자가 어떤 언어를 쓸지 모르는 채로** 전부 넣는 것이라 대부분이 낭비다.

**tree-sitter grammar와 갈리는 지점이 여기다.** grammar는 `parser.c` 수백KB~수MB라 번들할 수 있고(그래서 [native-editor-visual-mapping.md](native-editor-visual-mapping.md) §5의 1층이 **항상** 동작한다), 언어 서버는 언어마다 별개 프로세스에 수십MB라 번들할 수 없다.

**우리가 바이너리를 받지 않는다.** 대신 **패키지 매니저 명령을 터미널에 입력해 주고, 실행은 사용자가 한다.**

| 방식 | 신뢰 책임 | 채택 |
|---|---|---|
| 우리가 직접 다운로드(Zed `fetch_server_binary`) | **우리** — 배포처·체크섬·서명·플랫폼별 바이너리·업데이트 | ✗ |
| **패키지 매니저 명령을 우리 터미널에 입력** | **brew·npm 등 그대로** | **✓** |
| 문서로만 안내(Helix) | 사용자 | ✗ — 발견 실패를 알리지 않으면 사용자는 버그로 읽는다 |

**이 선택이 가능한 이유는 우리 제품이 터미널이기 때문이다.** 설치 과정과 출력이 사용자가 이미 보고 있는 화면에서 일어난다.

흐름:

1. 파일을 연다 → 서버 탐색 실패
2. **상태바가 알린다** — [native-editor-layering.md](native-editor-layering.md) §2.2가 *"조용히 줄어들면 사용자는 버그로 읽는다"*며 저하 표시 자리를 이미 잡아 두었다
3. 클릭하면 무엇이 없는지와 설치 명령을 보여준다
4. **새 터미널 탭을 열어 명령을 입력만 한다 — Enter는 사용자가 누른다**
   - **현재 탭에 넣지 않는다.** 그 탭이 셸 프롬프트라는 보장이 없다 — `vim`·REPL·`less`가 떠 있으면 명령이 그리로 들어가 사용자가 하던 작업을 망친다. 탭 하나가 느는 비용이 그 위험보다 싸다.
5. 완료 후 재탐색

- **입력까지만 하고 실행하지 않는 것이 경계다.** §8.1이 *"shell 없이 argv 실행"*까지 조여 둔 자세와 일관된다 — 사용자가 명령을 눈으로 확인하고 Enter를 누르는 그 한 단계가 "우리는 임의 명령을 실행하지 않는다"를 지킨다. 자동 실행은 그 경계를 무너뜨리면서 얻는 것이 키 한 번뿐이다.
- **언어별 설치 명령은 내장 기본값 + config override**다. 내장이 없으면 즉시 동작하지 않고, config가 없으면 사용자가 자기 환경(다른 패키지 매니저·사내 미러)에 맞출 수 없다. 폰트 fallback이 번들 기본값 위에 사용자 설정을 얹는 것과 같은 구조다.
- **서버가 없어도 편집기는 온전히 동작한다.** tree-sitter 1층이 색·접기·괄호 점프·타이핑 보조를 이미 제공하므로(§5), LSP 부재는 **기능 상실이 아니라 정확도 저하**다. `tic`이 없으면 `xterm-256color`로 폴백해 로컬이 절대 깨지지 않는 terminfo 계약([configuration.md](configuration.md))과 같은 자세다.
- **자동 다운로드는 이 결정으로 닫힌 것이 아니라 열어 둔다.** 하려면 배포처 신뢰·체크섬·서명 계약을 새로 써야 하고, 그것은 §8.1의 실행 경계와 별개 슬라이스다. 지금 그것을 LSP 표시와 같은 슬라이스에 넣으면 둘 다 흐려진다.

### 8.2 LSP seam

LSP는 다음 최소 seam만 요구한다.

- `didOpen/didChange/didSave/didClose`로 매핑 가능한 document revision event
- Content-Length framing을 control-plane ndjson과 분리한 transport
- server request/notification/response correlation, cancellation, restart/backoff
- diagnostic/completion/hover/definition/semantic-token의 bounded push
- workspace tool execution grant
- server→client `workspace/applyEdit`, `workspace/executeCommand`, file create/rename/delete, `window/showDocument`, 임의 URI open은 기본 거부하고 method별 사용자 승인/allowlist를 둔다.
- diagnostics/result에 root 밖 URI가 들어오면 표시와 파일 접근 권한을 분리한다. URI를 받았다는 이유로 grant가 확대되지 않는다.

TextMate, git staging, formatter는 LSP의 선행 조건이 아니다. 초기 syntax는 **CM6 내장 Lezer**(`@codemirror/language` + `@codemirror/lang-*`)로 시작하고, LSP semantic token이 부족하다는 측정이 있을 때만 TextMate/WASM을 재검토한다. (초판의 "Monarch"는 Monaco 토크나이저라 엔진 교체로 무효 — 정정.)

### 8.2a LSP seam 1단 — transport·수명·문서 동기화·진단 (2026-09-17, 계획 공격 뒤의 사용자 결정)

**계획 공격이 드러낸 것.** §8.2 의 seam 은 목록이고 코드는 **0 줄**이다 — 진단 층(visual-mapping §5.4)이 서고서야 「출처가 없다」가
보였다. `update_check`·`git_backend`는 `std.process.Child`(0.16에서 io 기반)를 피해 **posix fork+execve+pipe**로 띄운다.
SSH 전송은 `macos_spawn.spawnMapped`의 **CLOEXEC_DEFAULT+stdio 파이프**로 실행한다(같은 I/O 무관 경계).
오래 사는 스트림은 **비차단 fd를 세션 tick에서 drain**한다(`spawnAgentEvents`·`setNonBlockingFd`).
LSP도 비차단 drain 방식을 쓴다 — 스레드를 새로 두지 않는다.

**사용자 결정(2026-09-17).** ① 서버는 **번들하지 않는다**(§8.1a 그대로 — clangd 하나가 55.5 MB, 앱 실행 파일과 맞먹는다). ② 서버가
있으면 **워크스페이스마다 한 번 묻고 기억**한다(VS Code Workspace Trust 의 모양 — §8.1 의 「저장소 단위 신뢰」가 이것이다). ③ 없으면
**상태바에 설치 안내**를 띄우고 누르면 새 터미널 탭에 설치 명령을 **입력만** 한다(§8.1a 흐름 4 — Enter 는 사용자).

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **범위(1단)** | transport(Content-Length·JSON-RPC 2.0) · 수명(`initialize`/`initialized`/`shutdown`/`exit`, 죽으면 backoff 재시작 1·2·4s 세 번) · `didOpen`/`didChange`(**전문** — 문서 전체를 덮는 range 하나, 프레임당 한 번 최신 본문)/`didClose` · `publishDiagnostics` → §5.4 의 목록에 `.lsp` 출처로 합침 · 신뢰 프롬프트·기억 · 상태바 항목 · 설치 안내 | 진단이 오늘 표시 자리를 갖는 유일한 결과다. completion·hover·definition·semantic tokens·inlay 는 2단(표시 자리 §8.2·§8.3 이 먼저) |
| **하지 않는 것(1단)** | 서버→클라이언트 요청(`workspace/applyEdit`·`executeCommand`·`showDocument`·파일 생성/이름/삭제·`workspace/configuration`)은 **전부 거부**(`MethodNotFound` 응답 — 예외: `window/showMessageRequest`는 선택 없음 `null`, `workspace/semanticTokens/refresh`는 `null`과 재요청으로 받고, `workspace/inlayHint/refresh` 는 2026-09-22 §8.2n 에서 `null` 로 받는다; 보조 서버 §8.2u 의 `workspace/configuration` 은 고정 설정이 있는 서버(ESLint)에만 그 설정으로 답하고 `workspace/diagnostic/refresh` 는 `null` 로 받는다) · 증분 동기화 · 여러 root · ~~`didSave`~~(**2026-09-21 §8.2k 에서 섰다** — 「진단은 didChange 로 온다」가 rust-analyzer 실측에 뒤집혔다: rustc 진단은 저장에만 다시 돈다) | §8.2 「기본 거부하고 method 별 승인」— 승인 UI 가 없으니 1단은 거부만 |
| **서버 찾기** | 언어(§3.7a `Grammar`) → 실행 파일 이름 **내장 표**: zig→`zls` · c/cpp→`clangd` · typescript/javascript/tsx→**후보 셋을 차례로**(2026-09-20 사용자 결정 「tsgo 도 되어야」): `tsgo --lsp --stdio`(TypeScript 7 네이티브 — `@typescript/native-preview`; 파일 진단은 **pull 로만** 낸다 — 아래 「pull 진단」 §8.2u) → `typescript-language-server --stdio`(TS 5 계열) → `tsc --lsp --stdio`(`npm i -g typescript`@7 의 `tsc` 가 같은 네이티브 LSP; TS 5 의 `tsc` 는 `--lsp` 를 몰라 곧 죽고 backoff 뒤 「실패」로 선다). 찾아지는 **첫 후보**를 고르고 세션 동안 기억한다(`(root, exe)` 키); 하나도 없으면 첫 후보의 이름·설치 명령으로 「없음」. 「없음」인 채 다른 후보가 설치되면 다음 gate 가 그것으로 바꾼다 · rust→`rust-analyzer` · python→`pyright-langserver --stdio` · go→`gopls` · objective-c→`clangd`(2026-10-15) · **언어 서버 후보 확대 LS1**(2026-10-16 — [계획](plans/editor-lsp-servers-expand.md), maru 와 같은 능력으로 실측): swift→`sourcekit-lsp` · dart→`dart language-server --protocol=lsp` · csharp→`csharp-ls` · scala→`metals` · java→`jdtls` · kotlin→`kotlin-language-server` · php→`intelephense --stdio` · lua→`lua-language-server` · bash→`bash-language-server start`(languageId `shellscript`; **`.zsh` 는 안 다룬다** — 문법은 Bash 지만 그 서버의 shellcheck 가 zsh 셰뱅에 「zsh 는 지원하지 않음」 오류를 낸다(실측). 표의 칸 `Server.skip_extensions` 이고, 그 문서엔 주 서버가 없다 — 붙이기·상태바·호버·정보·신뢰 관리 모두 `serverForTerm` 하나로 본다) · yaml→`yaml-language-server --stdio` · toml→`taplo lsp stdio` · dockerfile→`docker-langserver --stdio` · json·css·html→`vscode-{json,css,html}-language-server --stdio` · ruby→`ruby-lsp`(LS4 — 파일 진단을 pull 로만 낸다; 아래 「pull 진단」 §8.2u) · 나머지(SQL·Markdown·XML·DTD·Make — 쓸 만한 서버가 없다) 없음. **사용자 셸 환경의 PATH → 통상 설치 위치**(`session.git_locate` 의 `fallback_dirs` — `/opt/homebrew/bin`·`/usr/local/bin`·`/Library/Developer/CommandLineTools/usr/bin`·`/usr/bin`) 순으로 우리가 찾고, 찾은 절대 경로를 그 환경으로 `macos_spawn.spawnGrouped`로 실행한다(`lsp_process.locate`·`spawn`). 사용자 셸 환경은 서버가 필요한 문서가 신뢰 범위 안(홈 root·저장소 밖이 아닌 곳)에 처음 생길 때, 또는 팔레트 「Language Server: Reload Shell Environment」로 로그인 셸을 한 번 띄워 담는다(`tool_env` — 앱 전체에 하나, [계획](plans/workspace-trust.md) WT3; 스위치 `lsp.shell-environment`) — Finder 로 띄운 앱도 `~/.cargo/bin`·`~/go/bin`·nvm 아래 서버를 찾는다. 담는 동안은 「없음」을 판정하지 않는다. 다시 읽기가 실패해도 앞서 담은 셸 환경은 지킨다(못 읽은 원인은 앱 로그에). 스위치를 껐거나 macOS 12.3 미만·지원 안 하는 셸이면 앱 환경(터미널 세션·셸 상태·`MARU_` 변수를 뺀 것)으로 찾는다(그때는 홈 아래 설치를 못 찾을 수 있다). 설치 명령도 같은 표(brew·npm) | §8.1a 「내장 기본값 + config override」— override 는 2단(설정 키가 언어 수 × 2 라 표시 슬라이스가 커진다; 1단은 내장 표만, `lsp.enabled` 토글 하나) |
| **신뢰** | 파일을 열어 서버가 필요하고 찾아지면 **신뢰 시트**(confirm 모달 + 안내 줄): 질문 「이 저장소에서 언어 서버를 실행할까요? 지금 필요한 서버: ‹서버›」 아래에 안내 줄 — 「서버는 사용자 권한으로 격리 없이 실행되며, 저장소 밖 파일·네트워크·ssh-agent 에 닿을 수 있습니다」·「저장소의 빌드 스크립트를 실행하고 툴체인을 내려받을 수 있습니다」·「이 허락은 이 저장소의 모든 언어 서버, 소스 컨트롤의 git 읽기·쓰기(필터·submodule·partial clone·훅·서명), 새 작업의 준비 명령(.maru/task.conf)에 적용됩니다」·(실행 파일의 출처가 shim·저장소 안일 때만) 「‹도구› shim 을 거쳐 실행되어 버전은 저장소가 고를 수 있습니다」·「실행 파일이 이 저장소 안에 있습니다」·「실행 파일: ‹찾아 낸 경로›」·「저장소: ‹root›」(경로 둘은 `~` 로 줄이고 가운데 줄임) — 허용/거부. shim 은 mise·asdf·pyenv·rbenv·nodenv·volta·proto·goenv·aqua 의 shim 폴더(사용자 셸 환경의 자리 변수를 따른다 — mise·aqua 는 `XDG_DATA_HOME` 도; 표에 없는 도구의 shim 은 경고 없이 경로만)와 rustup 대리(같은 폴더의 `rustup` 과 같은 파일 — `~/.cargo/bin`·Homebrew rustup 의 bin)다 — 띄운 경로를 그대로 보이고 shim 뒤의 진짜 바이너리는 풀지 않는다(다른 편집기와 같다). 안내는 안쪽 폭으로 줄바꿈해 끝까지 보인다. 높이가 모자라면 안내를 **끝부터** 줄이므로(한 행은 남는다) 순서가 우선순위다 — 대가가 맨 앞, 경로 줄이 맨 끝(`confirm.Note`). 다시 묻는 중에는 재확인 문장(어떤 키로 답하는지 — 키는 문장 맨 앞)이 그 앞에 서고, 그 문장 전부와 첫 대가 한 행은 메시지보다 늦게 줄인다. 실행 파일과 버전(§8.1 「해결된 executable 표시」·「실제 executable/version을 사용자 및 trace에 노출」): 팔레트 「Language Server: Show Server Info」가 지금 문서의 서버 상태·버전(서버가 `initialize` 의 `serverInfo` 로 알려 준 것 — 없을 수 있다; 128 바이트에서 자르고 제어 문자는 공백)·저장소와 신뢰 결정·실행 파일의 출처와 경로(떠 있으면 띄운 경로와 띄울 때 굳힌 출처, 아니면 지금 찾아 낸 경로 — 사용자 셸 환경을 담기 전·다시 읽는 중엔 찾지 않고 「셸 환경을 읽은 뒤에 찾습니다」; 경로가 맨 끝이라 길어서 잘려도 앞 줄은 남는다; 알림의 줄은 제어 문자를 공백으로; 묻지 않는 root 에서는 상태와 버전 두 줄만; 이름만 알려 주는 서버는 「알려 주지 않음 (‹이름›)」)를 알림으로 보이고, 서버를 띄울 때와 버전을 받을 때 앱 로그(`lsp` 범위)에 한 줄씩 남는다([워크스페이스 신뢰 계획](plans/workspace-trust.md) WT5a). 답은 **앱 전체에 표 하나**로 기억한다 — 키는 저장소의 (볼륨 UUID, 실제 경로)라 심링크·`/tmp`↔`/private/tmp`·대소문자만 다른 이름이 한 저장소이고, 같은 자리에 붙은 다른 디스크는 다른 저장소다. 같은 자리에 지우고 다시 받은 저장소는 같은 키라 신뢰가 이어진다(VS Code·JetBrains 와 같은 경로 단위 — [계획](plans/workspace-trust.md) 「결정 대기」, 2026-10-11 사용자 결정). 원격(SSH) 저장소의 키는 (목적지, 원격 실제 경로)다 — 목적지는 `maru ssh` 에 준 이름을 호스트만 소문자로 맞춘 것이라 같은 기계라도 다른 이름으로 붙으면 다른 키이고, 그 이름으로 붙는 기계가 진짜인지는 연결 때 ssh 의 `known_hosts` 검사가 지킨다(VS Code 와 같다 — [계획](plans/workspace-trust.md) WT7). 작업 root(서버의 rootUri·표시)는 연 이름 그대로이고, 묻기·띄우기 직전에 키를 다시 풀어 심링크 대상이 바뀌었으면 새 저장소를 묻는다(그 root 의 옛 키 서버는 내린다). 파일은 상태 디렉터리 `~/Library/Application Support/maru/lsp-trust`(줄마다 `allow\t‹볼륨 16진›\t‹실제 경로›` / `deny\t…` / `forget\t…`(결정을 지운다), 원격은 네 칸 `allow\tssh\t‹목적지›\t‹원격 실제 경로›` — 칸 수가 달라 옛 빌드는 무시한다, 마지막 줄이 이긴다, 개행으로 끝나지 않은 줄은 읽지 않는다). 옛 자리(설정 파일 옆 `lsp-trust`)는 새 파일이 없을 때 한 번 이관하고 지운다(갈리면 거부가 이긴다). 한 창의 답은 다른 창에도 선다(거부면 떠 있는 서버를 내리고 진단을 걷는다). 한 저장소는 한 창만, 지금 보고 있는 창(key 창)이 묻고 다른 창은 「허락 대기」로 기다린다 — 묻던 창이 포커스를 잃으면 질문이 포커스를 따라간다. 신뢰를 주는 것은 사용자의 답(모달의 「허용」 — 클릭, 또는 ← 로 옮긴 뒤 ⏎ 로 다시 묻게 하고 ⌘⏎)뿐이다(컨트롤 플레인·ABI 는 못 준다). 시트는 비동기로 뜨므로 **처음 포커스는 거부이고 글자 단축키를 받지 않으며, 화살표는 돌지 않고(허용은 ← 로만), ← 로 고른 허용의 ⏎ 는 한 번 더 묻고 그다음 키보드 허용은 ⌘⏎ 하나이며, 그 사이 다른 키·수식 키 조합은 처음으로 되돌린다**(`confirm.State.guardAsync`) — 편집기에 치던 ⏎ 는 거부로 기억되고(상태바에서 다시 묻는다), 치던 글자·화살표·⏎ 는 허락이 아니다. 거부하면 그 저장소에서는 안 묻고 안 띄운다 — 상태바 항목을 누르면 그 창에서 다시 묻는다(다른 창이 그 저장소를 묻는 중이면 그 답을 기다린다). root 를 못 열면 묻지도 띄우지도 않고 「실패 — 다시」다. **묻지 않는 root**: root 가 홈이거나 그 위(`/` 포함 — 홈 dotfiles `.git` 이 홈 아래 모든 파일의 root 가 된다)면, 또 root 에 `.git` 이 없으면(가장 가까운 `.git` 이 없어 파일의 부모 폴더가 root 가 됐다 — git 저장소 밖) 묻지도 띄우지도 않고 상태바에 이유를 보인다(서버 찾기보다 먼저 — 서버가 없어도 「설치」가 아니다). 누르면 root 부터 다시 본다(그 사이 상위 폴더에서라도 `git init` 했으면 묻는다). **관리**(계획 WT4a): 팔레트 「Language Server: Repository Trust…」가 표의 결정(허용·거부)을 목록으로 보이고, 고르면 확인 상자에서 **철회**(거부로 기억)·**잊기**(결정을 지운다 — 다시 묻는다). 「…Revoke/Forget Trust for This Repository」는 지금 문서의 저장소. 둘 다 모든 창에서 그 저장소의 서버를 유예 없이 그룹째 내리고 진단을 걷는다; 잊는 순간 떠 있던(또는 기다리던) 서버는 곧바로 묻지 않고 「결정 없음 — 묻기」(그 뒤에 새로 필요해진 서버는 열 때 묻는다). 상자는 저장소 경로를 맨 앞에, 되돌리지 않는 것(서버가 만든 캐시·빌드 산출물, 적용한 포맷·수정, 따로 떠난 데몬)을 적고, 처음 포커스는 취소다(Enter 는 아무것도 안 바꾼다). 파일에 못 남으면 「이번 실행에만」이라고 알린다. 컨트롤 플레인·CLI(계획 WT4b)도 조회·철회·잊기만 한다 — `maru editor lsp trust list|revoke <path>|forget <path>`(`lsp.trust.*`, [컨트롤 플레인 §6](control-plane.md)), 그리고 아래 감사 기록의 조회 `maru editor lsp trust log [--limit n]`(`lsp.trust.log` — 최근 n 건, 로컬 시각), 효과는 이 관리와 같은 길(표 → 각 창). 신뢰를 주는 명령은 없다. **감사 기록**([계획](plans/workspace-trust-audit.md)): 결정이 바뀔 때마다(같은 답을 다시 한 것·잊을 결정이 없던 잊기는 아니다) 신뢰 파일 옆 `lsp-trust-log` 에 한 줄 — `‹unix ms›\t‹동사›\t‹출처›\t‹상대›\t‹키›`(동사 `allow`·`deny`·`forget`, 출처는 신뢰 시트의 답 `sheet`·관리 상자 `manage`·컨트롤 플레인 `control`·옛 자리 이관 `migrate`, 상대 칸은 컨트롤 플레인의 철회·잊기면 그 요청을 보낸 소켓 상대(`LOCAL_PEERPID` — 그 소켓을 마지막으로 다룬 프로세스)의 `‹pid›:‹실행 파일 이름›`(이름은 64 바이트에서 글자 경계로 자르고 탭·제어 문자는 `?`, 이름을 못 읽으면 `?`), 상대를 못 읽었거나 다른 출처면 `-`, 키는 신뢰 파일과 같은 칸). 신뢰 파일과 따로 두어 옛 빌드와 섞여도 결정을 잃지 않는다. 256 KiB 를 넘으면 `lsp-trust-log.1` 로 옮겨(덮어쓴다) 파일은 둘까지, 소유자만 읽는다(0600), 끊긴 줄은 신뢰 파일과 같이 읽지 않는다. 못 남겨도 결정은 그대로 서고 알리지 않는다. 신뢰 목록의 행은 그 저장소의 마지막 기록이 **지금 결정과 같은 동사**일 때 「‹결정› · ‹시각› · ‹출처›」(그 시점의 로컬 시각 — 올해면 `MM-DD HH:MM`, 다른 해면 `YYYY-MM-DD`)를, 아니면 결정만 보인다(기록 없이 바뀐 결정에 남의 기록을 붙이지 않는다). 패널이 좁아 경로에 16 칸이 안 남으면 시각·출처를 빼고 결정만 보인다. **소스 컨트롤이 여는 같은 시트**(도크의 「신뢰 전」 줄·팔레트 「Source Control: Trust This Repository…」 — 질문 「이 저장소를 신뢰할까요?」, 안내 줄은 저장소 경로가 맨 앞; [도크 「말할 수 없는 상태」 표의 「신뢰 전 저장소」 행](editor-surface-dock.md))는 같은 표·같은 키·같은 거절·같은 키보드 방어이고, 사용자가 연 시트라 **취소를 거부로 기억하지 않는다** — 이 창에서 그 시트를 기다리던 서버는 「신뢰 결정 없음 — 묻기」가 된다(다른 창에서 기다리던 서버·그 뒤에 새로 필요해진 서버는 제 시트로 묻는다; 창이 포커스를 잃어 시트가 내려가면 답이 아니라 기다리던 서버가 포커스가 돌아올 때 제 시트로 묻는다). 언어 서버를 꺼도 그 시트는 남는다(git 읽기의 질문이다) | §8.1 「저장소(workspace) 단위 신뢰 하나」. zls 는 build_on_save 로 `zig build`(빌드 스크립트 실행), TS 서버는 node_modules 플러그인 — 저장소를 열기만 해도 코드가 도는 것을 사용자가 알고 허락해야 한다. 거부를 기억하는 이유는 「열 때마다 묻는 모달」이 곧 사용자를 허용으로 몰기 때문 |
| **root** | 그 Term 의 문서가 속한 **워크스페이스 root**(파일 트리의 root — `withinNavRoot` 가 쓰는 그것). 서버는 `(root, 실행 파일)` 마다 하나(TS·TSX·JS 처럼 언어 여럿이 한 서버를 나눠 쓴다 — 보조 서버 §8.2u 도 같은 열쇠). root 밖 문서는 서버를 안 띄운다 | §8.2 「root 밖 URI」 규칙의 전제 — 경계가 root 다 |
| **상태바** | 새 항목 `editor_lsp`(편집기 묶음, `editor_degraded` 바로 뒤 — 저하 계열이라 앞쪽): 「‹서버› 없음 — 설치」(클릭 → 새 탭 + 명령 입력) · 「‹서버›: 허락 대기」 · 「‹서버›: 시작 중」 · 「‹서버›: 다시 시작 중」(띄우기 직전, 또는 죽어서 backoff 를 기다림) · 「‹서버›」(연결) · 「‹서버› 실패 — 다시」(클릭 → 재시작) · 「‹서버› 거부됨 — 다시 묻기」(클릭 → 프롬프트) · 「‹서버› 꺼짐 — 홈 폴더는 저장소로 보지 않음」·「‹서버› 꺼짐 — git 저장소 밖」(묻지 않는 root, 클릭 → 다시 본다, 아이콘 없음 — 알림이 아니라 사실) · 「‹서버›: 신뢰 결정 없음 — 묻기」(잊은 저장소·이 창에서 소스 컨트롤의 신뢰 시트를 취소할 때 그 시트를 기다리던 서버, 클릭 → 프롬프트) · 「‹서버›: 셸 환경 읽는 중」(사용자 셸 환경을 담는 동안 — 「없음」을 판정하지 않는다) · 「‹서버› 없음 — 셸 환경을 못 읽음(다시 읽기)」(셸 환경을 못 읽어 앱 환경으로 대신했는데 못 찾았다, 클릭 → 다시 읽기 — 설치 탭을 열지 않는다; 다시 읽었는데도 못 읽으면 「‹서버› 없음 — 셸 환경을 못 읽음(설치)」, 클릭 → 새 탭 + 명령 입력 — 계획 workspace-trust WT3b). 언어에 서버 이름표가 없으면 항목 없음 | layering §2.2 「조용히 줄어들면 버그로 읽는다」. §8.1a 흐름 2·3·4 |
| **설치 안내** | 클릭 → `newTab` + `sendTextAsKeys(명령)` — **Enter 는 안 보낸다**. 명령: `brew install zls` · `brew install llvm`(clangd — Xcode 가 있으면 이미 `/usr/bin/clangd`) · `npm i -g @typescript/native-preview`(tsgo; TS 5 계열을 쓰려면 `npm i -g typescript-language-server typescript@5` — `typescript`@7 은 `tsserver.js` 가 없어 그 서버가 initialize 에서 죽는다) · `rustup component add rust-analyzer` · `npm i -g pyright` · `go install golang.org/x/tools/gopls@latest` · LS1: `xcode-select --install`(sourcekit-lsp — Xcode 가 있으면 이미 `/usr/bin`) · `brew install dart-sdk`·`metals`·`jdtls`·`kotlin-language-server`·`lua-language-server`·`taplo` · `npm i -g intelephense`·`bash-language-server`·`yaml-language-server`·`dockerfile-language-server-nodejs`·`vscode-langservers-extracted` · `dotnet tool install --global csharp-ls` · LS4: `brew install ruby-lsp`(자기 Ruby 를 든 Homebrew 공식 — ruby-lsp 문서의 권장은 프로젝트 Ruby 의 `gem install ruby-lsp` 이고, 그 길로 깐 것도 PATH 에 있으면 찾는다). **명령 밖의 전제**(명령 하나로 안 끝난다 — 이 절에 적는다): csharp-ls 는 `~/.dotnet/tools` 가 PATH 에 있고 `DOTNET_ROOT` 가 셸에 있어야 뜬다(brew .NET 의 caveat — 없으면 기동 실패로 선다) · bash-language-server 의 진단은 `shellcheck` 가 있을 때만(`brew install shellcheck` — 없으면 호버·완성만) · metals 는 첫 기동에 빌드 도구를 내려받아 진단까지 오래 걸리고(실측 79 s), 저장에 컴파일해 진단도 저장에 바뀐다 · ruby-lsp 는 첫 기동에 저장소의 `Gemfile` 을 평가하고 `bundle install` 로 `.ruby-lsp/` 에 합성 번들을 만든다(`Gemfile` 이 있는데 `Gemfile.lock` 이 없으면 기동 실패) | §8.1a 「입력까지만 하고 실행하지 않는 것이 경계다」 |
| **위치 인코딩** | `initialize` 에 `general.positionEncodings: ["utf-8", "utf-16"]`. 서버가 `utf-8` 을 고르면 byte 그대로, 아니면(기본 `utf-16`) 줄 안에서 UTF-16 code unit 을 세어 byte 로 옮긴다 | LSP 3.17 `positionEncoding`. clangd 는 utf-8 을 받아들이고 zls·tsserver 는 utf-16 만 — 둘 다 있어야 한다 |
| **진단 합치기** | `publishDiagnostics` 의 `uri` 가 열린 문서와 같고 `version`(있으면)이 지금 revision 과 같을 때만 받는다 — 아니면 버린다(§5 「revision 으로 폐기」). 그 문서에서 **그 서버의 칸**(주 서버 하나·보조 서버 §8.2u 마다 하나)을 **통째로 갈아 끼우고** 다른 서버의 칸과 `.syntax` 는 둔다. 진단은 그것을 낸 서버의 실행 파일 이름을 든다. `message` 와 `code`(문자열이든 정수든 글자로 — 호버 박스 §8.2b 가 `출처(코드)` 로 낸다)를 실어 온다. severity 1..4 → error·warning·info·hint, 없으면 error. root 밖 uri 는 무시(§8.2). 메시지는 서버 문자열을 **복사**해 든다(표시는 §8.3 호버가 오면) | §5 「출처가 여럿이어도 층은 하나」. 구문 오류와 서버 오류가 같은 줄에 겹치면 둘 다 선다(둘 다 참이다) |
| **동기화** | `didOpen`(languageId — **그 문서의 값**(`servers.languageIdForPath` — 문법의 값이되 CSS 문법의 `.scss`·`.less` 는 `scss`·`less`(CSS 서버가 `css` 로 받으면 `$c`·`@c` 에 거짓 오류가 셋씩, 실측); 서버를 나눠 쓰는 TS·TSX·JS 도 문서마다 — 클라이언트를 세운 문서의 값을 쓰면 `.ts` 뒤에 연 `.tsx` 가 `typescript` 로 갔다, §8.2u; JSON·CSS 의 `json`·`css` 로 보조 서버 Biome 도 해석기를 고른다)·version=revision·전문) → 편집마다 revision 이 오르면 **그 프레임 끝에 한 번** `didChange`(최신 전문·version). 전문은 **문서 전체를 덮는 range 하나**에 싣는다 — `contentChanges: [{range: {start: 0:0, end: 직전에 보낸 본문의 끝}, text}]`(2026-10-21, [계획](plans/editor-lsp-servers-expand.md) LS3). 끝은 **직전에 서버에 보낸 본문**(didOpen·didChange 가 보낸 것 — 재시작 뒤 다시 연 didOpen 도)의 마지막 줄 번호와 그 줄의 길이이고, 줄은 maru 의 줄 모델(`\n`·`\r\n` 경계 — 단독 `\r` 은 줄바꿈이 아니다; 진단·hover 의 위치와 같은 셈, 아래 「위치 인코딩」)로, 길이는 협상한 단위(utf-8 byte·utf-16 code unit)로 센다. **그 본문에 단독 `\r`(뒤에 `\n` 이 없는 것)이 있으면 그 다음 didChange 는 range 없는 전문이다** — 서버마다 줄 수가 갈려 끝을 하나로 셀 수 없다(실측: clangd·gopls 는 줄 내용으로, tsgo·pyright 는 명세대로 줄바꿈으로 센다 — 어느 한 모델로 세면 다른 쪽 서버의 사본에 찌꺼기가 남는다; U+2028·U+2029 는 명세의 줄바꿈이 아니고 줄바꿈으로 세면 gopls 가 어긋난다). range 없는 전문(`{text}`)도 명세는 허용하지만 ruby-lsp 가 `NoMethodError` 로 거부해 서버 사본이 연 때의 본문에 멈췄다 — 서버 열일곱(clangd·rust-analyzer·tsgo·typescript-language-server·pyright·gopls·zls·lua·yaml·css·docker·intelephense·dart·sourcekit-lsp·taplo·bash·ruby-lsp)에 같은 편집 열(한글·이모지 줄·개행 없는 끝·CRLF·빈 파일)을 두 꼴로 보내 ruby-lsp 밖에선 결과가 단계마다 같음을 쟀다. 끝을 틀리게 세면 거의 모든 서버가 조용히 어긋나고 rust-analyzer 는 죽는다 — 그래서 「서버 사본 = maru 본문」을 가짜 서버가 잰다(LSD 판정자). 서버가 알린 `change` 종류(`1` 전문·`2` 증분)와 무관하게 같은 꼴이다 — `change: 1` 인 bash-language-server 도 range 를 적용한다(실측). 문서를 닫으면 `didClose`. 큰 문서(§3.0 상한 넘음)는 안 보낸다 | 프레임당 한 번이면 타이핑 60Hz 에 60 회 전송 — Full 이라 전문 크기 × 60/s. 1 MB 문서면 60 MB/s: **1단의 알려진 대가**(증분 동기화가 2단인 이유). 상한을 넘는 문서는 아예 안 보낸다 |
| **수명·재시작** | 자식이 죽으면(읽기 EOF·`waitpid`) 1s·2s·4s 뒤 재시작, 세 번 실패하면 「실패」 상태로 멈춘다(클릭으로 재시도). 「죽음」에는 셋이 더 든다: `initialize` 에 30 초 안에 답이 없다(`initialize_timeout_ms`) · 서버가 stdin 을 안 읽어, **이미 밀린 쓰기**에 더 쌓으면 64 MiB(`lsp_process.max_pending_bytes` — 문서 상한 4 MiB(`max_sync_bytes`) 전문을 바쁜 서버가 못 읽는 사이의 편집 열 몇 번 분량)를 넘는다(밀린 것이 없을 때의 쓰기 하나는 크기와 무관하게 받는다 — JSON 이스케이프로 불어난 큰 문서가 정상 서버를 죽이지 않게) · root 디렉터리를 열지 못하거나 native 생성이 실패했다(자식을 게시하지 않고 기존 backoff로 재시도)(§8.1 「canonical cwd=root」 — 앱의 작업 디렉터리에서 엉뚱한 root 를 보지 않는다). `initialize` 를 **거절**하면 다시 띄워도 같으므로 곧장 「실패」다. 마지막 문서가 닫힌 뒤 30 초면 `shutdown`→`exit`, 5 초 안에 안 죽으면 SIGKILL. **서버를 내리는 일은 메인 스레드를 막지 않는다** — 세션에서 떼어 내(`lsp_process.handOff`) detach 된 거두기 스레드가 한다(창 닫기·끄기·죽은 서버; 제품의 결 — 멈춘 I/O 로 창 닫기가 굳지 않게). **앱 종료가 확정됐을 때만** 그 자리에서 기다린다(창은 이미 내려갔고, 스레드가 끝나기 전에 앱이 끝나면 그룹 SIGKILL 이 안 간다). **세션 종료**(창 닫기·앱 종료 — 세션은 창마다 하나다)와 **`lsp.enabled` 끄기**는 `shutdown` 왕복 없이 stdin 을 닫아(EOF) 스스로 내려가게 하고 그 세션의 서버를 합쳐 0.5 초(`quit_grace_ms`) 뒤 남은 것을 그룹째 SIGKILL 한다. 끄면 그 진단도 걷는다(신뢰 결정·서버 선택은 남는다). 죽음·시한·밀림·거절·스트림 오류는 곧바로 그룹째다. SIGKILL 뒤 거두기는 서버마다 3 초(`lsp_process.reap_after_kill_ms` — PTY 와 같다)까지, 못 거두면(끊긴 네트워크 볼륨의 I/O 대기 등) 좀비 하나가 남는다. 서버가 내려가면 그 서버의 응답을 기다리던 요청(semantic 색·인레이·심볼·접기·같은 낱말 강조·자동완성)을 놓고 다음 서버에 다시 묻는다. **서버는 제 프로세스 그룹의 우두머리이고 SIGKILL 은 그룹째다** — 서버가 띄운 빌드(zls 의 `zig build`·rust-analyzer 의 `cargo check`)가 고아로 남지 않는다. 실측(rust-analyzer 1.96.1·clangd·zls 0.16·tsgo·typescript-language-server·pyright·gopls): 모두 stdin EOF 만으로 끝나고(zls 는 첫 실행의 build runner 컴파일 중이면 2 초쯤 걸려 유예를 넘기고 SIGKILL 된다), 빌드 자식(rust-analyzer 의 `cargo check`·build-script, zls 의 `zig build`, tsserver)은 모두 **서버 그룹** 안이다 — rust-analyzer 는 EOF 에도 `cargo check` 를 스스로 거두지 않으므로 그룹째 SIGKILL 이 그것을 거둔다. 그룹 밖은 gopls 의 telemetry 자식 하나(다른 세션)인데 부모가 끝나면 스스로 끝난다. 한계: maru 를 터미널에서 직접 띄운 개발 실행에서는 서버가 그 터미널의 백그라운드 그룹이라 — 손자가 `/dev/tty` 를 읽으면 SIGTTIN 으로 멈추고(그룹째 SIGKILL 로는 거둔다), maru 가 정리 없이 죽으면(Ctrl-C) 터미널 신호가 서버 그룹에 닿지 않아 서버가 스스로 거두지 않는 빌드가 끝날 때까지 남는다(Finder·`open` 실행은 제어 터미널이 없어 해당 없다) | §8.2 「restart/backoff」·§8.1 「child/process-group 상한, kill/reap」. 30 초를 두는 이유는 탭을 오가며 여닫는 동안 서버를 매번 띄우지 않기 위해서다. 밀린 동안 전문 `didChange` 는 **새로 쌓지 않고** 밀린 것이 빠진 뒤의 tick 에 최신 본문 하나로 합친다(전문이라 나중 것이 앞 것을 대신한다 — range 의 끝은 서버가 마지막으로 받은 본문의 것이다) — 위치 요청 직전 동기화만 밀려 있어도 보낸다(그 요청의 위치가 지금 본문 기준이어야 한다) |
| **stderr** | `/dev/null`. 서버 로그는 우리 것이 아니다 | §8.3 「tool stdout/stderr 는 기본 제외」 |
| **관측** | 1단은 trace event 없음 — 상태바가 관측점이다. `editor.tool-started/completed` 는 §8.3 의 redaction 갱신과 함께 2단 | §8.3 「control-plane event 를 trace 에 넣는 PR 은 먼저 facade/trace-replay 를 갱신한다」 |

**관측점**: 판정자 `LSF*`(순수: Content-Length 프레임 인코더/디코더 — 부분 도착·두 프레임 붙음·헤더 대소문자·잘못된 길이) · `LSJ*`(순수: JSON-RPC
요청/응답 대조·id·알림·서버 요청 거부) · `LSP*`(순수: UTF-16 ↔ byte 위치·범위 → 진단·severity·version/uri 필터) · `LST*`(신뢰 표: LST1~5·LST13 순수 — 줄 형식·끊긴 줄·세대·묻는 자리·옛 형식 이관·잊기, LST6~12 플랫폼 — 키 정규화·볼륨·파일 자리·권한·이관·못 읽는 새 표·끊긴 줄 닫기) · `TAL*`(감사 기록 순수 — 줄 왕복·거절할 모양·끊긴 줄 닫기·상대 이름·마지막 기록·시각 표기) · `TAB1`(감사 기록 파일 — 바뀐 결정만·출처·원격 키·끊긴 끝·돌리기·0600) · `LSI*`(순수: 언어 → 서버·설치 명령 표) · `LSPB*`(제품 경계: **가짜 서버**(빌드가 내는 테스트 전용 실행
파일 `maru-fake-lsp` — 프레임을 읽고 initialize 에 답하며 didOpen/didChange 마다 진단 하나를 version 을 달아 낸다; didChange 는 받은 range 를 제 사본에 적용하고 사본 밖 위치는 거부한다 — 그 뒤의 표식·진단이 모두 그 사본에서 나와, 끝을 틀리게 센 동기화가 판정자 전반에 드러난다)로 파일을 열면
프롬프트 → 허용 → didOpen → 진단이 §5.4 표에 `.lsp` 로 서고, 편집하면 version 이 맞는 것만 남고, 서버가 죽으면 backoff 재시작,
거부하면 안 뜨고 기억되며, 없으면 상태바 「설치」가 새 탭에 명령을 입력한다; `LSPB10` 은 서버 없이 상태바 문구를 phase × 언어로 잰다; `LSPB2` 는 신뢰 시트의 안내 줄과 그 순서(실행 파일의 출처 경고·경로 줄 포함)를, `LSPB40` 은 「Show Server Info」(아직 안 띄움 — 셸 환경 전엔 실행 파일을 안 찾음·서버가 알려 준 이름과 버전·서버가 보낸 개행·긴 버전을 담을 때 거름·내린 뒤엔 지난 버전이 아니라 「떠 있지 않음」·응답 기다림·버전을 안 알려 주는 서버·다시 띄우면 지난 버전을 지움·경로가 맨 끝·상한을 넘으면 「…」·LSP 꺼짐)를, `LSPB41` 은 실행 파일의 출처(rustup 대리 = 같은 폴더의 `rustup` 과 같은 파일 — 하드 링크·심링크·같은 폴더의 다른 파일·`rustup` 없는 폴더·저장소 안이 이김·심링크 root 의 두 표기·저장소 밖 링크가 저장소 산출물을 가리킴)를, `LSJ serverText` 는 서버가 보낸 이름·버전 담기(상한·글자 경계·제어 문자·빈 이름은 없음)를, `LSPB42` 는 앱 로그의 경로 사본(같은 규칙)을, `LSPB28` 은 묻지 않는 root 의 정보(gate 가 보기 전에도·`git init` 뒤 누르기 전에도 두 줄)를, `LSPE15` 는 출처의 자리 변수가 사용자 셸 환경의 것임(담기 전엔 정보 명령이 실행 파일을 안 찾고, 다시 읽는 동안에도 띄운 서버의 출처는 그대로)을, `LSPE1` 은 출처 경고 없는 다섯 줄 시트를, `LSPE16` 은 환경 제외 목록(gate 가 창의 설정으로 정함·서버 환경에서 빠짐·끝 `*` 접두와 정확한 이름·이름 목록 상자의 「제외됨」과 값 없음·고르면 닫힐 뿐·목록을 바꿔도 셸을 다시 안 띄움)을, `LSPE17` 은 제외 목록이 앱 전역(처음 연 창의 설정이 이김·세팅 커밋·빈 값 비우기·다른 창의 미러는 사본·바꾸는 자리 넷을 자리마다·편집 칸보다 긴 값은 편집에 안 들임)임을, `LSPE18` 은 이름 목록 명령(아직 안 읽었으면 읽기를 시작하고 「읽는 중」·다시 열면 이름·LSP 꺼짐 알림)을, `tool_env` 의 cwd 판정자는 셸 cwd 가 `HOME` 이고 쓸 수 없는 `HOME`(없는 폴더·상대 경로·파일)이면 `getpwuid` 임을, `LSPX1` 은 제외 목록 판정(정확한 이름·끝 `*`·공백·빈 항목·가운데 `*` 는 글자)을, `LSPO1`~`LSPO4`(`exe_origin`) 는 shim 자리와 자리 변수를, `LSJ serverInfo` 는 응답 해석을, `LSPE1`~`LSPE14` 은 사용자 셸 환경(읽는 동안 「셸 환경 읽는 중」·다 읽으면 그 PATH 에서 찾아 묻고 그 환경으로 띄움·스위치를 끄면 셸을 안 띄움(켜기만으로도 안 띄움 — 다음 gate 가)·못 읽었으면 그렇게 말하고 클릭이 다시 읽음·다시 읽어도 못 읽으면 설치로 돌아감·꺼 둔 스위치에서 다시 읽기는 셸을 안 띄움·언어 서버가 꺼져 있으면 다시 읽기가 그렇다고 알림·읽기 시작·다 읽음에 결과를 안 받은 창도 다시 그림·후보가 여럿인 언어에서 읽는 동안 선 클라이언트를 다 읽은 뒤 고른 서버가 이어 씀(그것을 세운 문서가 닫히고 다른 문법의 문서만 남아도)·다시 읽는 동안 처음 보는 문법은 담아 둔 환경으로 찾음·읽는 동안 다른 창의 허용·거부가 와도 문서 없는 「준비 중」은 그대로이고 다 읽은 뒤 「없음」이 먼저·읽는 동안 잊으면 「결정 없음」이 되고 다 읽은 뒤 곧바로 묻지 않음·설치하고 다시 읽는 사이 다른 문법이 그 서버를 세웠으면 같은 (root, 서버) 클라이언트가 둘이 되지 않음·셸 환경을 지킨 실패에서 못 찾으면 보통 「없음 — 설치」·창마다 다른 설정 미러로 셸이 다시 뜨지 않음·다시 읽는 중인 클라이언트도 거부를 따름·서버가 필요한 문서가 신뢰 범위 안에 생길 때만 시작(홈 root 문서로는 안 띄움)·다른 창에서 바꾼 스위치를 세팅 화면이 따라감)을, `tool_env` 판정자는 가짜 로그인 셸로 인자·홈·제어 터미널 없음·프로세스 그룹 리더·새는 fd 없음·시한과 그룹째 끝냄·`Malformed`·조용한 대신(스위치·macOS 12.3 미만·지원 안 하는 셸)·낡은 워커 결과 버림·읽는 중에 끄면 늦게 온 셸 결과를 안 받음·다시 읽기가 실패해도 담은 셸 환경을 지킴(「못 읽음」은 앱 환경으로 대신했을 때만)을, `LSPB37` 은 시트의 기본값(거부 포커스·치던 글자는 답이 아님·⏎ 는 거부·→ 는 돌지 않음·← 로 고른 허용은 한 번 더 묻고 그 사이 글자·⌘← 는 처음으로·「← ⏎ ← ⏎」는 허락이 아님·⌘⏎ 가 허용)을 실제 키 경로로, `LSPB20`~`LSPB27` 은 앱 전역 신뢰(두 창 사이 전파·key 창만 묻기·실제 경로 키와 심링크 교체·신뢰 부여 자리의 수·문서 닫힌 서버의 다시 묻기·키를 못 구하는 root·root 의 새 키·옛 키를 묻던 모달)를, `LSPB32`~`LSPB36` 은 신뢰 관리(목록·철회·잊기 — 모든 창에서 바로 내림, 잊은 저장소는 묻지 않음, 「이 저장소」 명령의 알림, 「결정 없음」 클릭이 문서 닫힌 서버를 안 띄우고 root 판정부터 다시, 목록 휠·막대·`~/…` 거르기·연 뒤 잊힌 저장소, 저장 실패 알림)를, `LSPB28`·`LSPB29` 는 묻지 않는 root(홈·저장소 밖 — 이유가 「설치」보다 먼저, 누르면 root 부터 다시 보고 문서 닫힌 서버는 안 띄운다, 심링크가 저장소 밖으로 바뀌면 다시 띄울 때 판정)를, `LSPB19` 는 서버 없이 그 시트가
두 언어 × 기본·좁은 창에서 경고를 「…」 없이 끝까지 보이고 낮은 창에서도 맨 앞의 대가를 남기는지를 잰다;
`LSPB11`~`14` 는 수명 — 가짜 서버의 스위치(`MARU_FAKE_LSP_GRANDCHILD`·`_INIT`·`_STOPREAD`, `tools/fake_lsp.zig`)로 손자가 그룹째 거둬지는지·
세션 종료가 stdin 을 먼저 닫는지·initialize 시한과 거절·밀린 쓰기의 합치기와 상한(상한 초과는 `write` 에 직접 넣는다; 내려간 서버의 기다림을
놓는지)·끄기(같은 손자 스위치로 stdin 을 먼저 닫는지·손자까지 거두는지·진단이 없어지고 기다림을 놓는지, 다른 문서의 자동완성 기다림은 남기는지,
상태만 정리해도 서버가 남지 않는지); `LSPB17` 은 묻는 중에 끄면 모달을 내리고 기억하지 않는지; `LSPB15`·`16`·`18` 은 서버 없이 `lsp_process` 층만
— `/bin/sleep`·`/bin/pwd`·`/bin/cat`·셸로 그룹이 서는지·root `chdir` 실패에 실행하지 않는지·fd 를 새지 않는지·밀린 쓰기가 순서대로 한 번씩
나가는지, 거두기 스레드가 메인 스레드를 막지 않고 제 사본으로 유예 뒤 그룹째 내리는지, EOF 유예를 지키고 그동안 stdout 을 비우는지, 이미 거둔
서버를 그대로 넘기는지를 본다) · `SBL4`(제품 경계: 상태바 항목을 **포인터로** 눌러 새 탭) ·
실측: clangd 로 C 파일(캡처).

**적대적 검증(2026-09-17, 1~5회차 · 변이 40)**: 1회차 순수 13 → 생존 1 · 2회차 제품(신뢰·수명·동기화) 16 → 생존 7 · 3회차 프로세스·상태바·설정
11 → 생존 4 · 4회차 재실행 12 → 생존 1 · 5회차 재실행 1 → 0. 살았던 것과 세운 판정자:
- **A12** 신뢰 파일이 접두 일치 — `deny /a/sub` 이 `/a` 의 답이 되면 안 된다(`LST3` — 앱 전역 표의 `get`, 두 방향).
- **B2** 프로그램이 닫은 모달을 거부로 기억 — 알림 토스트가 모달을 덮어도 파일 줄 수가 그대로고, 토스트가 사라지면 다시 묻는다(`LSPB2`).
- **B4** 파일의 deny 를 무시 — 새 세션(상태를 비우고 pump)의 클라이언트가 `denied` 이고 프로세스가 없다. 앞 단언은 **취소가 직접 세운**
  denied 만 봤다(`LSPB2`).
- **B5** 신뢰 대기 중에도 띄움 — root 가 둘(`sub/.git`)이면 다른 root 의 문서는 「허락 대기」·프로세스 없음, 답이 오면 그 차례(`LSPB2`).
  같은 root 둘만 있던 픽스처에선 안 보였다.
- **B7** 서버 요청에 답 안 함 — 가짜 서버가 `srv-1` 응답을 못 받으면 WARN message 를 `fake: warn noack` 으로 낸다. 클라이언트의
  `rejected_requests` 카운터는 「세고 안 보내는」 변이를 못 잡는다 — **서버 쪽에서 봐야 한다**(`LSPB1`).
- **B12** 보낸 version 을 안 굳힘 — tick 셋을 더 돌려도 didChange 가 1 이다(응답이 같은 tick 에 오면 카운터 하나로는 산다 — 걸음 수로 잰다).
- **B13** 재시작 뒤 didOpen 대신 didChange — 편집 하나가 있었는데도 didChange 수가 그대로다(가짜 서버는 둘을 같이 받아 진단만으론 안 갈린다).
- **B16** `lsp_dirty` 안 올림 — provider 를 뗀(트리 없는) 프레임에서 `WARN ` 을 빼면 표의 `.lsp` 항목이 둘 → 하나. 첫 판정자는 message 문자열을
  봤는데 **`lsp_messages` 버퍼의 조각이라 낡은 항목도 같은 자리의 새 글자를 가리켰다**(같은 길이 `fake: N`) — 4회차에서 살아 개수로 바꿨다.
- **C3** EOF 를 데이터 없음으로 — 가짜 서버 `HANG`: stdout 만 닫고 살아 있다(exit 가 없어 reap 으론 안 보인다) → 죽여서 재시작·복구(`LSPB1`).
- **C4** stderr 를 stdout 에 합침 — 가짜 서버가 시작 시 stderr 에 한 줄을 쓴다(clangd 가 그렇다). 섞이면 프레임이 깨져 ready 가 안 된다.
- **C5** 끄기 설정 무시(pump) — 「다시 묻기」를 눌러 둔 채 끄면 묻지 않는다. 할 일이 없는 상태에서 끄면 안 보였다.
- **C9** 상태 항목이 안 눌림 — `activateStatus` 직접 호출은 그 위 층(클릭 가능 판정)을 안 지났다. `SBL4` 가 포인터를 태운다.

판정자를 세우다 잡은 **판정자 결함**: `LSPB1` ⑸ 가 표식을 「0..5」로 지워 `WARN ` 이 지워지고 `STALE BOOM` 이 남은 채 초록이었다 —
`received_diagnostics` 가 클라이언트 합산(픽스처 doc.zig 의 zls 몫이 섞임)이고 ready 는 didOpen 이 죽이기 **전에** 잠깐 참이라 크래시 루프를
「복구」로 읽었다. 표식은 자리를 찾아 지우고, 복구는 「**그 version 의** 진단이 왔다」로 잰다.

**요청 id 는 i32 안(2026-09-20 실측 뒤의 결정).** 종류마다 `id_span = 1e8` 칸: hover `1e8+seq` · definition `2e8` · signatureHelp `3e8` · formatting `4e8` ·
rename `5e8` · completion `6e8` · codeAction `7e8` · codeAction/resolve `8e8` · completionItem/resolve `9e8` · semanticTokens `10e8` · foldingRange `11e8` · references `12e8` · implementation `13e8` · typeDefinition `14e8` ·
declaration `15e8` · inlayHint `16e8`(`rpc.zig` 의 base 상수, `nextSeq` 가 칸 안에서 돌린다, `classify` 는 칸으로 가른다; 가장 큰 칸 16e8+1e8-1 = 1,699,999,999 < 2^31). 처음엔 `N×1e9+seq` 였고 JSON-RPC 로는 적법하지만, **rust-analyzer(와 ruff 등 Rust `lsp-server` 크레이트 서버)는 정수 id 를 i32 로만
읽어** 넘치는 요청을 **알림으로 오인해 버린다** — `6_000_000_001` 짜리 completion 이 stderr 에 `unhandled notification` 으로만 남고 응답이 없었다(hover·definition 만
i32 안이라 그 둘만 됐다). 실 rust-analyzer 에 프레임을 그대로 재생해 잡았다(§8.2g-b 실측). 관측점 `LSJ13`(가장 큰 칸 끝 ≤ i32 최대 · seq 가 칸 안에서 돌고 0 을
건너뜀 · 칸 경계 · 칸 밖은 무시). 아래 절들의 id 표기는 이 표를 따른다.

**`initialized` 의 `params` 는 빈 객체 `{}` 다(2026-09-22 실측 뒤의 정정).** 1단부터 `.{}`(빈 튜플)로 적어 **`[]` 로 나가고 있었다.** rust-analyzer·clangd·
typescript-language-server 는 받아 줘서 안 보였는데, **tsgo 는 `InvalidParams: cannot unmarshal JSON array into InitializedParams` 로 거부한 뒤 그 뒤 모든
통지·요청을 `ServerNotInitialized` 로 버린다** — 제품에서 tsgo 는 진단·접힘·힌트 무엇도 낸 적이 없었고, 이 문서의 tsgo 「실측」은 전부 프로브 스크립트
(`initialized{}` 를 바르게 낸다)로 잰 것이라 갈림을 못 봤다(「못 쟀다」 줄이 결함을 숨기는 자리 — 서버별 프레임 재생만이 제품을 잰다). 인레이 캡처(§8.2n)에서
`MARU_LSP_SERVER_OVERRIDE` 에 `tee` 래퍼를 끼워 **와이어를 그대로 떠서** 잡았다. 가짜 서버가 이제 tsgo 꼴로 엄격하다(`params` 가 객체가 아니면
`ServerNotInitialized`) — 되돌리면 LSP 판정자 15개가 빨개진다(변이 D11).

**늦게 온 응답은 사용자가 그사이 연 오버레이를 건드리지 않는다(2026-10-08, 적대적 검증의 재현 뒤 결정).** 응답은 키를 누른 순간이 아니라
**도착한 순간** 처리된다. 기다리는 사이 사용자가 오버레이를 열었으면 응답은 그 위에 무엇을 띄우지도, 그것을 닫지도 않는다.
- **결과가 「여는 것」이면 통째로 버린다** — 빠른 수정 메뉴(§8.2h, `LATE1`)·참조 피커(§8.2l, `LATE2`). 판정은 입력을 받는 오버레이 전부
  (`AppSession.interactiveOverlayOpen` — 찾기 입력·팔레트·설정·확인창·피커·메뉴·알림 패널·팝업 이름 바꾸기 상자. 지나가는 토스트는 아니다).
  다시 누르면 된다. 예전에는 메뉴가 알림 패널과 함께 열렸고, 피커는 사용자가 연 설정·팔레트를 닫고 떴다.
- **정의로 이동은 이동도 「없음」 알림도 버린다**(§8.2c, `LATE3`) — 알림이 치던 찾기·팔레트를 닫고, 이동은 팔레트 아래의 활성 문서를 바꾼다.
  판정은 `AppSession.responseWouldDisplaceOverlay` — 위 집합에서 **알림 패널만 뺀 것**이다. 알림은 패널을 닫지 않고 함께 있으므로
  ([notifications](notifications.md) 「다른 오버레이와의 관계」) 패널만 열려 있으면 예전 그대로 간다.
- **결과가 「사용자가 확정한 편집」이면 편집은 적용하고 알림은 미룬다**(`AppSession.showResponseNotice`) — 이름 바꾸기(§8.2f, `LATE4`)·포맷(§8.2e)·
  빠른 수정 항목 적용(§8.2h resolve, `LATE3`). 알림(`showNotice`)은 다른 오버레이를 닫고 확인창을 취소하므로, 늦은 「N곳 바꿈」이 사용자가 치던
  찾기·팔레트를 닫아 **이어 치는 글자가 문서로 들어갔다**(재현: 정의 「없음」 응답이 팔레트·설정·찾기 입력을 닫고 리셋 확인창을 취소했다).
  미룬 알림은 밀어낼 것이 없어진 뒤의 tick 에 뜬다 — **버리지 않는 이유는 실패다**: 서버 오류·「문서가 바뀌어 버림」·거부는 편집이 안 보이는 것
  말고 알 길이 없다(알림은 알림 목록에 남지 않는다). 하나만 들고 새것이 이기며, 그사이 다른 알림이 뜨면 미룬 것은 버린다.
- 자리는 판정자가 센다(`LATE5`) — 응답 함수 본문에 `showNotice` 직접 호출이 0 이고 `showResponseNotice` 가 정해진 수다.
- 관측: `editor_{code_action,references,definition}.dropped_behind_overlay` · `response_notices_deferred` · `response_notices_flushed`.
- **하지 않은 것**: LSP 밖의 늦은 알림(저장·git·파일 감시 등)은 이 규칙 밖이다 — 같은 `showNotice` 를 타지만 응답 경로가 아니다.
  **알려진 한계**: 참조 피커가 열린 채 늦은 포맷·이름 바꾸기가 적용되면 피커의 행은 적용 전 위치를 가리킨다(예전에는 알림이 피커를 우연히
  닫았다). 포맷을 누르고 응답 전에 `⇧F12` 의 응답이 먼저 와야 생기는 좁은 순서라 남겼다.

### 8.2b LSP 2단 ① — 호버 박스와 진단 메시지 (2026-09-17, 계획 공격 뒤의 결정)

**계획 공격이 드러낸 것.** ① [native-editor-ui §8.3](native-editor-ui.md) 은 「재활용할 컴포넌트가 없어 작은 신규가 필요하다」고 적었는데
그 사이 **`popup_box`(2026-09-14)** 가 앵커 팝업의 기하(아래에 두고 안 들어가면 위로 뒤집고 workspace 로 당김)를 단일 출처로 갖게 됐다 —
신규는 **내용 배치(줄·스크롤)** 뿐이다. ② 그 절은 「언제 띄우고 언제 사라지는가」를 계약 밖(§12)으로 뒀고 계획 표는 「LSP 가 선행」이라
적었다 — 1단(§8.2a)이 서서 선행이 풀렸다. 여기가 그 정책의 자리다. ③ 진단 층(visual-mapping §5.4)은 「메시지 표시 자리 없음」을 남겼다 —
같은 박스가 낸다(VS Code 도 마커 호버와 언어 호버를 한 박스에 합친다). ④ 가장 가까운 선례는 **선택 헬퍼**(send-selection §6.2)다:
모달이 아니고(`.not_an_overlay`), 닫는 자리를 경로마다 심지 않고 **프레임마다 같은 질문 묶음을 다시 묻는다**. 그 규율을 그대로 쓴다.

**레퍼런스(동작만).** VS Code `editor.hover`: `enabled` on · `delay` 300ms · `sticky` true(포인터가 박스 위로 가면 남는다) · `hidingDelay`
300ms · `above` true(**위를 선호**) · 숨김: 편집기 밖으로 나감·스크롤·모델 변경·수정자 아닌 키·드래그 선택. Zed `hover_popover_enabled`
true · `hover_popover_delay` 300 · `hover_popover_sticky` true · `hover_popover_hiding_delay` 300. 둘이 같은 값이라 300ms 를 기본으로 둔다.
**위·아래는 우리 계약(§8 규칙 2 — 아래, 안 들어가면 위)을 따른다** — VS Code 의 `above` 는 설정이고, 우리 팝업 셋(메뉴·드롭다운·프리뷰)이
이미 아래-먼저다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **트리거** | 편집기 본문 위에서 포인터가 **한 자리에 `editor.hover-delay`(기본 300ms) 머물면** 그 글자의 offset 으로 연다. 글자가 없는 자리(줄 끝 뒤·빈 줄)는 열지 않는다. 드래그 중·버튼 눌림·오버레이(모달·메뉴·알림) 열림·비교 뷰에서는 열지 않는다 | VS Code·Zed 300ms. 「글자 없음 → 안 연다」는 헬퍼 §6.2 ③과 같은 이유 — 빈 자리에 뜨는 상자는 가린다 |
| **키보드** | 팔레트 명령 `show_hover`(「Editor: Show Hover」)가 **caret** offset 으로 연다. 기본 chord 없음 — VS Code 의 `⌘K ⌘I` 는 두 단계 chord 라 우리 키 계약(단일 chord)에 없다 | §8 규칙 1(앵커는 caret 또는 포인터) |
| **앵커** | 그 offset 이 든 **낱말**(selection.zig 의 단어 규칙 — 코드용) 의 시작 글자 셀. 서버 응답에 `range` 가 있으면 그것이 낱말을 대신한다. 상자는 그 셀 **한 줄 아래**, `popup_box.below_flip_up` | 헬퍼와 같은 좌표 출처(`bodyAnchor` — 렌더가 굳힌 행 배열) |
| **내용 순서** | ① 그 offset 을 덮는 **진단**(§5.4 목록) — **VS Code 마커 호버의 모양**(2026-09-17 사용자 결정): 메시지는 **평문**(아이콘·severity 색 없음 — gutter 글리프가 이미 있어 상자 안에서는 중복이고, VS Code 도 severity 를 정렬에만 쓴다), 그 **아래 줄**에 흐린 색으로 한 칸 들여 `출처(코드)`(출처만이면 `출처`, 코드만이면 `(코드)`, 둘 다 없으면 줄 없음). 메시지는 message 의 첫 줄(진단의 출처는 서버뿐이다 — 시각 매핑 §5.4, 2026-10-15), 출처 = 그 진단을 낸 서버의 실행 파일 이름(한 문서에 서버가 여럿이면 — §8.2u — 서버마다 다르다), 코드 = `Diagnostic.code`(문자열·정수 — §8.2a 표에 실어 온다). 진단이 여럿이면 severity 높은 것부터. ② 서버 `textDocument/hover` 의 contents. ①·② 사이 빈 줄 하나 | VS Code `markerHoverParticipant`(MIT, 동작만): 메시지 span + 아래 줄 `source(code)` 불투명도 0.6·6px 들여쓰기, 아이콘·색 없음, severity 는 정렬. 「View Problem」·「Quick Fix」 동작 줄과 related information 은 「하지 않는 것」 |
| **마크다운** | §8.3 의 축소 규칙 그대로 — 펜스는 살리고(이 슬라이스는 **색 없음**), 인라인 코드·굵게·이탤릭은 기호만 지우고, 목록은 `• `, 표·이미지·링크는 평문. `MarkedString{language,value}` 는 펜스로 친다. 순수 모듈 `session/editor/hover_text.zig` | §8.3 「이것은 마크다운 렌더러가 아니다」 |
| **요청** | 포인터가 머문 자리마다 요청 하나(id 는 `1e8+seq`(§8.2a id 표), 문서마다가 아니라 클라이언트마다 seq). **응답이 오면** 그 seq 가 지금 기다리는 것일 때만 연다 — 낡은 응답은 버린다. 서버가 없거나(ready 아님) 진단만 있으면 지연 뒤 **바로** 연다. 서버가 있고 진단도 있으면 응답을 기다린다(진단만 먼저 띄우면 응답이 와서 상자가 커지며 흔들린다) — 응답이 2초 안에 안 오면 진단만 연다 | `$/cancelRequest` 는 안 보낸다(1단 「하지 않는 것」과 같은 폭 — 낡은 응답을 버리는 것으로 충분) |
| **닫힘** | 프레임마다 다시 묻는다(헬퍼 규율): 그 문서가 보이는가 · 그 줄이 아직 그려졌는가 · revision 이 같은가 · 입력을 받는 오버레이가 없는가(토스트·포커스 없는 찾기 막대는 닫는 이유가 아니다 — §8.2g). 그 위에 즉시 닫는 것: 포인터가 **낱말 밖이면서 상자 밖**으로 감(sticky — 상자 위는 남는다) · 수정자 아닌 키 · 스크롤(상자 밖 휠) · 상자 밖 클릭(그 클릭은 흘려보낸다) · `Esc`(소비하지 않는다) · Term/탭 전환 | VS Code 숨김 조건 목록. 「상자 위는 남는다」가 §8.3 의 자체 스크롤을 가능하게 한다 |
| **크기·스크롤** | 폭 = 가장 긴 줄(EAW 표시폭) + 좌우 1칸, **상한 80칸**; 높이 = 줄 수, **상한 12행**. 넘치면 상자 안 휠로 스크롤(`scroll_area` 규칙 — 행 단위) · 긴 줄은 상한 폭에서 자른다(랩 없음 — 시그니처는 한 줄로 읽히는 편이 낫다) | §8.3 「높이를 제한하고 넘치면 자체 스크롤」. 폭 80 은 VS Code 기본 최대 폭(≈500px)과 같은 자릿수 |
| **모달 아님** | `modalInputRole` = `.not_an_overlay`(헬퍼·`key_hints` 자리). 키는 편집기로 그대로 간다(단, 키가 오면 닫힌다) · 받는 포인터는 상자 안 휠뿐 | 헬퍼 §6.2 「고르기를 마쳤을 뿐인 사용자에게서 키를 뺏으면 안 된다」 |
| **켜고 끄기** | `editor.hover`(기본 켬) · `editor.hover-delay`(ms, 기본 300, 0..5000). 끄면 포인터 트리거만 꺼지고 `show_hover` 명령은 남는다 | VS Code `editor.hover.enabled` 를 꺼도 `showHover` 명령은 남는다 |
| **하지 않는 것(이 슬라이스)** | 시그니처 힌트(`signatureHelp` — 활성 파라미터 추적은 별도) · 펜스 syntax 색 · 링크 이동·액션(quick fix·View Problem) · 진단의 related information · 메시지 둘째 줄 이후(clangd 의 note 나열 — 첫 줄이 요지다) · 호버 안 포커스/키보드 스크롤 · `hidingDelay`(포인터가 낱말과 상자 사이 틈을 지나는 유예 — 상자가 한 줄 아래에 붙어 있어 틈이 없다) · 비교 뷰 | §8.3 「링크 이동은 팝업이 감당할 상호작용이 아니다」 |

**구현이 계약에 되먹인 것(2026-09-17).** ① 포인터 아래의 글자는 **클릭의 caret 반올림과 다르다** — `byteAtPoint` 는 셀 중점에서 다음
경계로 반올림하므로(caret 은 글자 *사이*) 셀 오른쪽 절반에서 다음 글자가 잡혔다(HOVB1 실측 1 → 2). `content.clusterAtPoint` /
`hit.bodyPointMode(.cluster)` 가 「그 cluster 의 픽셀 범위가 x 를 덮으면 그 글자」로 답한다(§4.1g 의 두 뜻). ② 모달 quad 는 `modal_padding_px`
(12px)만큼 사방으로 **커져 그려진다** — 상자를 낱말 줄 바로 아래에 두면 그 padding 이 낱말 줄의 아래 2/3 를 가렸다(제품 캡처 실측). 간격을
padding 만큼 둔다(`popup_box.gap_px`); sticky·휠 판정도 **보이는** rect(`visibleRect`)로 한다. ③ 캡처 하니스: `MARU_FORCE_EDITOR_HOVER=1`
이 caret 자리에서 `show_hover` 를 부른다(포인터 정지는 헤드리스로 못 만든다) — 작업 공간 복원 알림이 떠 있으면 먼저 내린다(오버레이가
있으면 상자가 서지 않으므로).

**적대적 검증(2026-09-17, 1~4회차 · 변이 41)**: 1회차 순수 13 → 생존 1 · 2회차 chrome·상태 기계 16 → 생존 2 · 3회차 배선·요청 12 → 생존 4 ·
4회차 재실행 7 → 0. 살았던 것과 세운 판정자:
- **A6** 별 뒤가 공백이어도 여는 기호로 — `a * b and c*` 가 「a  b and c」가 됐다. 기존 픽스처는 닫는 별 앞도 공백이라 짝이 안 맞아 못 갈랐다(`HVT5`).
- **B4** 뒤집지 않고 당김 — 앵커 790 은 당겨도 앵커 위라 안 갈렸다. 앵커 700·12행 상자로 「당기면 앵커를 덮는다」를 잰다(`HOVX3`).
- **B15** revision 이 달라도 남음 — 편집 직후 `refresh` 를 물으면 행 배열이 비어 「행 없음」으로 닫혀 revision 검사가 안 보였다. **제품 순서**
  (pane 프레임을 그려 행을 다시 세운 뒤 오버레이를 묻는다)대로 프레임을 먼저 그린다(`HOVB1` ⑺).
- **C6** 클릭 배선 — `mouseDown` 직접 호출은 `mouse()` 의 그 줄을 안 지났다. 제품 진입점으로 눌러 닫힘 + 클릭 통과(caret 이 둘째 줄)를 잰다.
- **C7** tick 배선 · **C12** 응답 시간 초과 — `hover_client.tick` 직접 호출은 `AppSession.tick` 의 그 줄을 안 지났고, 가짜 서버는 늘 답했다.
  `MUTEHOVER`(답하지 않는 서버) + 제품 `tick` 만 돌려 2s 뒤 진단만으로 열리는 것을 잰다(`HOVB1` ⑽).
- **C8** 프레임이 안 냄 — `overlayFrameNeeded` 만 봤다. `buildChromeOverlayPrep` 이 `✖` 글자를 싣는지 본다.
판정자를 세우다 잡은 것: 같은 픽셀로 돌아온 포인터는 「안 움직였다」라 판정이 안 선다 — 실제 포인터는 딴 데를 지나 돌아오므로 판정자가
한 픽셀 옮긴다(제품 결함 아님).

**적대적 검증 — 진단 줄 모양(2026-09-17, 1~4회차 · 변이 15)**: 1회차 code 파싱 4 → 생존 1 · 2회차 줄 조합 8 → 2 · 3회차 경계 3 → 2 · 4회차 재실행 5 → 1(선언한 등가).
- **A2** code 저장소를 미리 안 잡음 — 작은 픽스처에선 재할당이 안 나 못 갈랐다. 진단 50 개·code 100 byte 로 재할당을 내고 **모든 슬라이스가 지금
  저장소 안을 가리키는지 주소로** 잰다(`LSP3` — 읽지 않고 주소로: 해제된 메모리를 읽는 판정은 우연히 초록일 수 있다).
- **B6** severity 순 · **B8** 첫 줄만 · **C1** 반열림 끝 — 같은 자리를 덮는 진단이 하나뿐이었다. 가짜 서버 `INFO`(첫 줄 0..1, 두 줄 message)로
  offset 0 은 error → info, offset 1 은 error 만(`HOVB1` ⑾).
- **C2** 코드만 있을 때 괄호 — 오늘 닿을 수 없다(`.lsp` 는 서버 이름이 늘 있고 `.lint` 는 아직 없다). 등가로 적고 코드 주석에 남겼다.

**관측점**: `HVT*`(순수: 마크다운 축소 — 펜스·인라인 기호·목록·표·`MarkedString`) · `HL20`(순수: `clusterAtPoint`) · `HOVX*`(chrome: 크기 상한·
스크롤·padding 간격·뒤집기·view) · `LSP3`(순수: code 저장소) · `LSJ5`(순수: hover 요청 id·응답 대조·`contents` 세 모양) ·
`HOVB*`(제품 경계: 가짜 서버가 `textDocument/hover` 에 답한다 — 포인터 정지 → 지연 → 요청 → 응답 → 상자(줄 내용·자리) · 낱말 밖으로 나가면 닫힘 ·
키·스크롤·편집으로 닫힘 · 진단 자리에선 서버에 묻지 않고 진단 문장(첫 줄 + `서버(코드)`)으로 열림 · `show_hover` 가 caret 에서 연다 · 낡은 응답은 버린다 · 끄면 포인터로 안 열린다).

### 8.2c LSP 2단 ② — 정의로 이동과 되돌아가기 (2026-09-18, 계획 공격 뒤의 결정)

**계획 공격이 드러낸 것.** ① [visual-mapping §5.2](native-editor-visual-mapping.md) 의 수렴 진입점(`navigateTo`)과 되돌아가기 스택은 섰고 심볼
피커·`F7`·`F8` 이 쌓아 왔는데, **되돌아갈 키·명령이 없다**(`navigateBack`/`navigateForward` 는 판정자만 부른다 — 「기능은 섰는데 손이 닿지
않는다」의 또 한 사례). ② 그 진입점은 `(경로?, byte offset)` 을 받는데 LSP 는 `(line, character)` 를 **서버 인코딩**으로 주고, 대상 파일은
아직 안 열려 있을 수 있어 offset 을 미리 셀 수 없다 — 열고 나서 그 문서로 풀어야 한다. ③ root 밖 URI 는 §5.2 가 「알리되 열지 않는다」고
정했지만 알리는 자리가 없었다. ④ 키 계약(`ETX4`)은 편집기 컨텍스트 표에 `⌃` 조합을 막는다 — 되돌아가기의 VS Code mac 기본이 `⌃-` 라
**예외 갈래를 열어야 한다**(사용자 결정, 아래). ⑤ `⌘클릭` 은 `input.url-click-modifier` 의 링크 열기와 같은 수식키인데 편집기 본문에는
링크가 없다(링크 감지는 터미널 Term 만) — 같은 수식키가 편집기에서는 정의로 간다.

**레퍼런스(동작만).** VS Code macOS 기본: `F12` = `editor.action.revealDefinition` · `⌃-` = `workbench.action.navigateBack` · `⌃⇧-` =
`workbench.action.navigateForward` · `⌥F12` = peek · `⌘클릭` = 정의로 이동. 정의를 못 찾으면 편집기 안에 「No definition found for 'x'」.
결과가 여럿이면 peek 목록. Zed 도 `F12`·`⌘클릭`·`⌃-`.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **트리거** | `goto_definition` — `F12`(편집기 컨텍스트 표 ⑶ 기능키) · **`⌘클릭`**(편집기 본문 위, 눌린 글자 = `.cluster` 판정) · 팔레트 「Editor: Go to Definition」. caret(키) 또는 포인터(클릭) 자리의 offset 으로 `textDocument/definition` | VS Code·Zed 와 같은 키. `⌘클릭` 은 링크 열기(`url_at`)가 먼저 보고 편집기에는 링크가 없어 `mouse()` 로 떨어진다 |
| **요청** | id 는 `2e8+seq`(hover 의 `1e8+seq` 와 같은 꼴 — §8.2a id 표). 응답이 오면 **지금 기다리는 seq** 일 때만 움직인다 — 낡은 응답은 버린다. 서버가 없거나 ready 아니면 무동작 | §8.2b 와 같은 규율 |
| **결과** | `Location` · `Location[]` · `LocationLink[]` — **첫 항목**. `LocationLink` 는 `targetSelectionRange`(없으면 `targetRange`)의 시작. `null`/빈 배열이면 알림 토스트 「정의를 찾지 못했습니다」 | VS Code 의 「No definition found」. 여럿의 목록(peek)은 「하지 않는 것」 |
| **이동** | §5.2 의 `navigateTo` **하나**로 — `NavTarget` 에 `(line, character, 인코딩)` 변형을 더해 **연 뒤 그 문서로 offset 을 푼다**(열기 → 풀기 → 펴기 → caret → 스크롤). 같은 파일이면 파일 열기 없이 같은 경로 | §5.2 「출처가 여럿이어도 경로는 하나다」 |
| **root 밖** | `withinNavRoot` 가 거부하면 열지 않고 알림 「루트 밖이라 열지 않습니다 — ‹경로›」 | §5.2 「표시와 접근을 가른다」 · §8.2 「URI 를 받았다는 이유로 grant 가 확대되지 않는다」 |
| **뒤로·앞으로** | `navigate_back` = `⌃-` · `navigate_forward` = `⌃⇧-`(`_` 도) · 팔레트 「Editor: Go Back / Go Forward」. 스택은 §5.2 것 그대로(창 하나에 하나, 닫힌 Term 은 건너뜀). 편집기 Term 컨텍스트에서만 — 터미널 Term 에서는 `⌃-` 가 PTY 로 간다 | **사용자 결정(2026-09-18)**: VS Code mac 기본을 따른다(§1.1 「VSCode 사용자 무회귀」). 키 계약에 `⌃` 예외 갈래 ⑷ 를 연다 — [키 입력](key-input-and-shortcuts.md) 「편집기 Term 컨텍스트」 |
| **하지 않는 것** | 여러 결과의 목록·peek(`⌥F12`) · ~~declaration/typeDefinition/implementation~~(**§8.2m 에서 섰다** — 2026-09-22, 같은 피커) · ~~references~~(**§8.2l 에서 섰다** — 2026-09-21, 참조 피커) · `⌘` 호버 밑줄(링크처럼 보이기) · 「정의로 이동 → 선택」(caret 만 놓는다 — §5.2) · stale 위치 보정 | 다음 조각들 |

**구현이 계약에 되먹인 것(2026-09-18).** ① **제품 캡처가 결함을 잡았다** — 파일 트리 root 가 `/` 인 창에서 같은 파일의 정의가 「root 밖」이 됐다:
`repo_path.underRoot` 의 경계 검사(`path[r.len] == '/'`)가 root `/` 에서 `//…` 만 통과시켰다. root 가 `/` 면 모든 절대 경로가 아래다(`CRUMB4`).
breadcrumb 표시가 같은 함수를 쓰므로 그쪽도 같은 판정이었다. ② 정의로 이동은 「파일 1개 = Term 1개」 유일성(`fileTermForPath`) 위에 선다 —
`file_entry` 없이 연 Term(판정자·캡처 훅의 `openPathInActivePane`)은 그 밖이라 같은 파일이 **또 열린다**. 제품 경로(파일 트리·`navigateTo`)는
전부 `openFileTermInActivePane` 이라 해당 없음이고, 판정자는 그 길로 연다. ③ 가짜 서버의 definition 답 모양은 **문서마다** 기억한다 —
전역 하나로 두면 다른 문서의 뒤늦은 `didOpen` 이 되돌린다(GOTO1 실측). ④ 캡처 훅 `MARU_FORCE_EDITOR_GOTO_DEF=1`: 요청이 나간 순간 caret
훅의 래치를 세운다 — 응답이 caret 을 옮긴 뒤 다음 프레임의 caret 훅이 먼저 돌아 되돌렸다.

**적대적 검증(2026-09-18, 1~4회차 · 변이 23)**: 1회차 순수 9 → 생존 1 · 2회차 제품 8 → 1(+무효 2 → 유효로 재실행) · 3회차 배선 6 → 1 · 4회차
재실행 5 → 1(선언한 등가).
- **B5** `⌘클릭`이 포인터가 아니라 caret 자리로 — 가짜 서버가 늘 같은 자리를 답해 「어디서 요청했는가」가 안 보였다. 첫 항목의 character 에
  **요청한 자리를 되돌리게** 하고, caret(2)과 포인터(1)를 갈라 잰다(`GOTO1`).
- **C6** 요청 seq 가 안 오름 — 판정자가 seq 를 손으로 세웠다. 요청마다 `waiting_seq` 가 1·2 로 오르는 것을 잰다.
- **B8** character 를 byte 로 — 가짜 서버가 utf-8 을 골라 등가였다. `MARU_FAKE_LSP_UTF16=1` 로 utf-16 을 고르게 하고 `가 x;` 의 byte 3 이
  character 1 로 가는 것을 되돌아온 자리로 잰다(`GOTO2`).
- **B1**(무효 → `seq > waiting_seq` 만 버리는 변이로 재실행) — 낮은 seq 의 낡은 응답이 움직였다 → `GOTO1` ⑺ 이 잡는다.
- **A9** `ETX4` ⑷ 의 전역 겹침 대조 — 오늘 전역에 `⌃` chord 가 없어 **등가**. 관문으로 남기고 코드 주석에 적었다.

**관측점**: `LSJ6`(순수: definition 요청 id·결과 세 모양·`LocationLink` 의 selection range 우선) · `CRUMB4`(순수: root `/`) · `GOTO2`(utf-16
서버 — character 단위) · `GOTO1`(제품 경계: 가짜 서버 — `F12` 로 같은
파일 안 이동(caret·되돌아가기 표식) · `⌃-`/`⌃⇧-` 로 뒤로·앞으로 · `⌘클릭` · 다른 파일(새 Term 이 열리고 caret) · root 밖(알림·안 열림) ·
`null`(알림) · 낡은 응답 버림) · `ETX4` 의 ⑷ 갈래(`⌃` 예외 목록).

### 8.2d LSP 2단 ③ — 시그니처 힌트 (2026-09-18, 계획 공격 뒤의 결정)

응답 번호는 서버마다 따로 센다. 현재 대기의 Client와 요청 당시 surface·문서·저장 대상 epoch를
확인하며, 다른 서버의 빈/본문 응답은 대기를 끝내거나 상자를 닫지 못한다. 같은 원본의 추가
트리거는 응답 뒤 한 번으로 합치지만, 다른 원본의 트리거는 이전 대기를 취소하고 새로 요청한다.
빈 결과도 이전 위치의 응답이므로, 합쳐진 트리거가 있으면 표시를 닫은 뒤 현재 위치로 한 번
더 요청한다. 합쳐진 트리거가 없거나 원본이 더 이상 보이지 않으면 요청하지 않는다.
닫힌 원본·Save As와 검증 범위는 [응답 소유 계획](plans/lsp-signature-reference-origins.md)을 따른다.

Save As가 새 대상을 실제 adopt하면 이전 대상에서 이미 표시된 시그니처도 종료한다.
같은/공유 뷰를 순회해 해당 원본만 정리하며, 다른 문서의 표시나 새 대기는 보존한다.
취소·쓰기 실패는 기존 표시를 유지한다. 실제 파일과 혼합 원본 대조는
[표시 수명 검증](plans/lsp-tooltip-save-as.md)을 따른다. 호버는 기존 버전 갱신 경로에서 닫힌다.

원본 서버가 종료되면 응답이 올 수 없는 시그니처 대기를 놓아 다음 트리거가 새로 요청하도록 한다.
종료 시에는 proc가 이미 제거됐을 수 있어 ready 조회와 문서 결합 조회를 구분한다. 다른 root·
보조 서버의 종료와 다른 호버 소유권은 보존한다. [서버 종료 복구](plans/lsp-signature-restart.md)에
실제 프로세스 재시작과 직접 알림 주입의 증거 경계를 적는다.

**계획 공격이 드러낸 것.** ① [native-editor-ui §8.3](native-editor-ui.md) 은 호버와 시그니처를 **한 박스**로 계약했고 그 박스(`hover_box`)가
§8.2b 로 섰다 — 새로 서는 것은 「언제 띄우고 무엇을 강조하는가」뿐이다. ② 오버레이 raster 는 run 마다 **색**만 낸다(굵게 없음, `metal_lowering`
`placeText`) — 활성 파라미터 강조는 색 role 로 한다. ③ 트리거 글자는 서버가 준다(`signatureHelpProvider.triggerCharacters` — clangd 는
`(`·`,`·`<`… 여섯) — 1단은 `initialize` 응답에서 인코딩만 읽었으므로 이것을 더 읽는다. ④ 호버와 상자를 나눠 쓰므로 **주인**이 있어야 한다 —
시그니처가 열려 있는 동안 호버는 열지도 닫지도 않는다. ⑤ `ParameterInformation.label` 이 `[start, end]` 이면 그 offset 은 **협상한 위치
인코딩**의 단위다(LSP 3.17 「offsets are based on a UTF-16 string representation as `Position.character`」 — 협상 뒤엔 그 인코딩) →
`position.byteInLine` 으로 label 의 byte 로 옮긴다.

**레퍼런스(동작만).** VS Code `parameterHintsModel`: 트리거 글자·재트리거 글자(열려 있을 때)·열려 있는 동안의 caret 이동·내용 변경이 다시
묻고(`triggerKind`·`isRetrigger`·`activeSignatureHelp`), 결과가 `null`/빈 배열·blur·**마우스로 caret 이동**·설정 끔이면 닫는다. 지연 120ms.
`⇧⌘Space` = `editor.action.triggerParameterHints`. `↑↓` 로 시그니처를 오간다(`cycle`). Zed 는 `auto_signature_help` 기본 **false**.
우리는 VS Code 를 따른다(§1.1 「VSCode 사용자 무회귀」 — 기본 켬).

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **트리거** | ⑴ 타이핑한 글자가 서버의 `triggerCharacters` 에 있으면(`insertText` 의 마지막 byte) `signatureHelp`(`triggerKind` 2·그 글자) ⑵ 열려 있는 동안 `retriggerCharacters`(`)` 등)도 같다 ⑶ 열려 있는 동안 revision 이나 caret 이 바뀌면 다시 묻는다(`triggerKind` 3·`isRetrigger`) — 요청이 나가 있으면 표시해 두었다가 응답 뒤 한 번 ⑷ `trigger_parameter_hints`(`⇧⌘Space`·팔레트) 는 어디서든(`triggerKind` 1) | VS Code 와 같다. 지연은 두지 않는다 — 요청은 한 번에 하나이고 응답이 갈아 끼운다 |
| **서버가 없거나 `signatureHelpProvider` 가 없으면** | 타이핑 트리거 없음, 명령은 무동작 | — |
| **결과** | `signatures` 가 비면 닫는다. `activeSignature`(없으면 0)·`activeParameter`(시그니처 것 → 전체 것 → 0). 줄: ① `‹i/N› ‹label›`(N > 1 일 때만 카운터) — 활성 파라미터 구간은 **테마 accent 색**(`accent_bar` — 탭 언더바와 같은 색; `focus_accent` 는 어두운 테마에서 회색이라 덜 강조돼 보였다, 캡처 실측) ② 파라미터 documentation ③ 시그니처 documentation(마크다운 축소 §8.3). 문자열 label 은 시그니처 label 안의 첫 일치 | VS Code 도 활성 파라미터를 굵게·강조색 — 우리 raster 는 색만 |
| **자리** | caret 의 셀 아래(§8 규칙 2 — 아래, 안 들어가면 위), `hover_box` 그대로(80칸·12행·padding 간격). caret 이 움직이면 프레임마다 따라간다 | §8.3 「같은 박스」 |
| **닫힘** | 결과 없음 · `Esc`(소비하지 않는다) · 상자 밖 클릭(흘려보낸다) · 마우스 클릭으로 caret 이 옮겨짐 · 문서가 안 보임·비교 뷰·입력을 받는 오버레이(토스트·포커스 없는 찾기 막대 제외 — §8.2g) · `editor.parameter-hints` 끔. **키 입력은 닫지 않는다** — 타이핑하면서 보는 것이 존재 이유다(호버와 다른 점) | VS Code 「마우스 caret 이동은 닫는다」 |
| **호버와의 관계** | 상자의 주인은 하나다: 시그니처가 열려 있으면 호버는 열지도(포인터 정지 무시) 닫지도 않는다. 시그니처가 열릴 때 호버는 닫힌다 | §8.3 「한 박스」 |
| **켜고 끄기** | `editor.parameter-hints`(기본 켬). 끄면 타이핑 트리거만 꺼지고 명령은 남는다 | `editor.hover` 와 같은 관계 |
| **하지 않는 것** | `↑↓` 로 시그니처 오가기(첫 조각은 활성 시그니처 하나 + 카운터) · 상자 안 포커스 · 굵게(raster 가 색만) · 자동완성 뒤 자동 트리거(Zed `show_signature_help_after_edits`) · 지연 120ms | 다음 조각 |

**구현이 계약에 되먹인 것(2026-09-18).** ① **위치 요청은 지금 본문 기준이어야 한다** — `add(` 를 친 직후의 `signatureHelp` 가 그 프레임의
`didChange` 보다 먼저 서버에 닿아 옛 본문의 자리를 봤다(SIG1 실측: `null`). §8.2a 의 「프레임당 한 번」 동기화는 그대로 두되, 위치를 싣는
요청(hover·definition·signatureHelp)이 나가는 순간에는 밀린 `didChange` 를 먼저 보낸다(`flushDocument`). ② 편집 직후에는 행 배열이 비어
caret 앵커가 없을 수 있다(`refreshAfterEdit` 가 스냅숏을 버린다) — 응답은 임시 자리로 열고 다음 프레임의 `refresh` 가 자리를 잡는다.
③ 캡처 훅 `MARU_FORCE_PARAM_HINTS=1` 이 caret 자리에서 명령을 부른다.

**적대적 검증(2026-09-18, 1~4회차 · 변이 27)**: 1회차 순수 8 → 0 · 2회차 상태 기계 10 → 3 · 3회차 배선·주인 9 → 3 · 4회차 재실행 4 → 1(선언한 등가).
- **B1** 트리거 글자가 아니어도 묻는다 — 닫힌 채 `z` 를 쳐도 요청 수가 그대로인지(`SIG1`).
- **B9** 대기 중의 트리거를 잊는다 — 대기(seq 55)를 손으로 세우고 명령 → 안 보내고 `dirty`, 응답 뒤 한 번 더 보낸다.
- **B10** 열릴 때 호버를 안 내린다 — 호버를 먼저 띄운 뒤 명령으로 열면 호버의 줄이 비어야 한다(주인은 하나).
- **C4** 마우스 caret 이동의 닫기 — **닿을 수 없는 코드**였다: 상자 밖 눌림은 `mouse()` 머리의 `hover_client.mouseDown` 이 먼저 닫고(주인이
  시그니처면 시그니처를) 상자 안은 삼킨다 → 걷어냈다. **C6** 호버 tick 의 `active` 검사 — 상자 열림 검사가 이미 막아 등가 → 걷어내고 불변식
  (「시그니처가 열려 있으면 상자가 열려 있다」)을 주석으로. **C7** 호버 refresh 의 `active` 가드 — 프레임이 시그니처를 먼저 묻고 `hide` 도 같은
  가드라 등가. 호출자가 늘어나는 날을 위해 남기고 주석에 적었다.

**관측점**: `LSJ7`(순수: 요청 id `3e8+seq`·context·capability 파싱·`signatureHelpProvider` 트리거 글자·결과의 활성 시그니처/파라미터
기본값·label 세 모양) · `SIG1`(제품 경계: 가짜 서버 — `(` 를 치면 열리고 첫 파라미터가 accent, `,` 로 둘째, `)` 로 닫힘, `Esc`, 명령, caret
이동 재요청, 끄면 명령만, 호버가 안 열림).

### 8.2e LSP 2단 ④ — text edits 적용과 문서 포맷 (2026-09-18, 계획 공격 뒤의 결정)

**계획 공격이 드러낸 것.** ① [document-model §3.6](native-editor-document-model.md) 의 세 규칙(undo 하나·커서 보존·revision 검증) 중 **둘은
이미 서 있다** — `delta.apply` 가 변경 여럿을 한 연산으로 적용하며 같은 연산에서 selection 을 밀고(삭제 구간 안이면 시작으로 접는다 —
`mapOffset`), 제품의 `applyEditAsOne` 이 그것을 되돌리기 하나·스크롤·caret 추종까지 묶는다. 새로 서는 것은 **LSP `TextEdit[]` → `Delta`
변환**(줄·글자 → byte, 정렬, 겹침 거부)과 **revision 검증**뿐이다. ② 첫 소비자를 rename 이 아니라 **문서 포맷**으로 둔다 — rename 은 새 이름을
받는 입력 UI 가 필요한데 그런 오버레이가 없다(`input_box` 는 설정의 숫자 위젯). 포맷은 UI 없이 §3.6 의 세 규칙을 전부 지난다(파일 전체가 바뀌고
caret 은 남아야 한다). ③ `FormattingOptions` — 그 문서의 **들여쓰기 단위**(`Tab` 키·`indent_lines` 가 넣는 것 — 파일에서 감지, [문서 모델](native-editor-document-model.md)
§3.9a)를 보낸다: 공백 파일이면 `insertSpaces = true`·`tabSize` = 그 폭, 탭 파일이면 `insertSpaces = false`·`tabSize = editor.tab-width`(VS Code 도
감지한 모델 옵션을 보낸다 — 처음엔 「탭 문자」로 고정해 공백 파일을 서버가 탭으로 바꿔 포맷할 수 있었다; 2026-10-13 고침). 서버가 프로젝트 설정
(`.clang-format` 등)을 우선하면 그것이 이긴다. ④ 겹치는 edit 은
명세가 금한다(「must not overlap」) — 거부하고 **아무것도 적용하지 않는다**(반만 적용된 문서를 만들지 않는다, §3.6 「실패하면 문서가 그대로다」).

**레퍼런스(동작만).** VS Code `editor.action.formatDocument` = `⇧⌥F`, `editor.formatOnSave` 기본 false. 포맷 뒤 caret·스크롤은 남는다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **변환** | `TextEdit{range, newText}` 배열 → `delta.Change[]`: `range` 의 `{line, character}` 를 서버 인코딩으로 byte 에(`position.offsetOf`), `start` 오름차순 정렬(같은 start 의 삽입은 온 순서), **겹치면 전부 거부**(`error.Overlap`), 줄 밖은 문서 끝으로 clamp. `newText` 는 복사해 적용이 끝날 때까지 든다 | `Delta.isWellFormed` 의 불변식(정렬·비겹침)을 변환이 만든다 |
| **revision** | 요청 때의 `document_state.State.notifications.lsp_version` 을 기억하고 응답 때 다르면 **버린다** + 알림 「문서가 바뀌어 포맷 결과를 버렸습니다」. 서버 응답에는 version 이 없으므로 클라이언트가 잰다 | §3.6 「revision 이 어긋나면 버린다」 |
| **적용** | `applyEditAsOne` — 되돌리기 **하나**, selection 은 delta 가 민다(삭제 구간 안이면 시작으로), 스크롤 앵커 보존, caret 추종 | §3.6 세 규칙 · 「별도 경로를 만들지 않는다」 |
| **트리거** | `format_document` — `⇧⌥F`(편집기 컨텍스트 ⑴ `⌘` 없는 `⌥`) · 팔레트 「Editor: Format Document」. 서버가 없거나 `documentFormattingProvider` 가 없으면 무동작. 응답이 빈 배열이면 무동작(이미 정리됨) | VS Code 키. 저장 시 포맷은 §8.2r(같은 요청·같은 적용 — `⌘S` 가 응답 뒤에 저장한다) |
| **요청** | id `4e8+seq`, `options = {tabSize, insertSpaces}` — 그 문서의 들여쓰기 단위(위 ③: 공백 파일이면 참·그 폭, 탭 파일이면 거짓·`editor.tab-width`). 보내기 전에 밀린 didChange 를 먼저 보낸다(`flushDocument`, §8.2d 와 같다). 나가 있는 요청이 있으면 **새 것이 대체**한다 — 앞 응답은 seq 가 달라 버려진다(구현이 되먹인 것: 「나가 있으면 무시」로 두면 답을 안 주는 서버(HANG) 뒤로 포맷이 영영 막힌다) | 위 ③ · 정의로 이동과 같은 seq 규율 |
| **거부** | `Overlap`·`Malformed` 는 **아무것도 적용하지 않고** 알림 「포맷 결과를 거부했습니다 — 겹치거나 모양이 틀립니다」. 응답이 오류(`error` 멤버)면 결과 없음과 같이 무동작 | 위 ④ |
| **적용 대상** | 요청한 **문서**(surface) — 탭을 옮겨 안 보여도 문서가 살아 있으면 적용한다(포맷은 화면이 아니라 문서에 하는 것 — hover·시그니처의 「보이는 Term 에만」과 다르다). 닫혔으면 버린다 | §3.6 은 문서 모델의 규칙이다 |
| **하지 않는 것** | 범위 포맷(`rangeFormatting`) · 타이핑 시 포맷 · rename(입력 UI 뒤) · `WorkspaceEdit`(여러 파일 — rename 과 함께) · 포맷 뒤 caret 을 「같은 글자」로 되돌리는 것 이상(줄바꿈이 재배치되면 근사) | 다음 조각 |

**관측점**: `LSJ8`(순수: formatting 요청 id·options·`textDocument/formatting` capability) · `TXE*`(순수: `TextEdit[]` → `Change[]` — 정렬·같은 start
삽입 순서·겹침 거부·인코딩·줄 밖 clamp·빈 배열) · `FMT1`(제품 경계: 가짜 서버 — `⇧⌥F` 로 두 줄이 한 번에 바뀌고 undo 하나로 돌아오며 caret 이
같은 글자를 가리킨다 · 낡은 revision 은 버리고 알린다 · 겹침(`BADFMT`)은 거부하고 알린다 · 읽기 전용이면 요청이 안 나간다 · 빈 결과 무동작 · 낡은 seq · 요청한 문서가 안 보여도 적용) · `FMT2`(제품 경계: capability 없는 서버(`MARU_FAKE_LSP_NOFMTCAP`)에는 `⇧⌥F` 가 요청을 안 보낸다). 가짜 서버는 `options` 가 계약(`insertSpaces=false`·`tabSize≥1`)과 다르면 `null` 을 내고(제품 경계에서 options 를 잰다), 줄마다 첫 공백 묶음을 한 칸으로 줄이는 edit 을 **역순**으로 낸다(정렬은 클라이언트의 몫), `NOFMT` 면 `null`.

**적대적 검증(2026-09-18, 1~4회차 · 변이 38)**: 1회차 순수 13 → 0(무효 3 → 유효로 재실행) · 2회차 상태 기계·요청 17 → 1(무효 2 → 유효로 재실행) ·
3회차 배선 8 → 4 · 4회차 재실행 7 → 0. 선언한 등가 3:
- **B17** 오류 응답의 `result` 를 그대로 넘긴다 — JSON-RPC 2.0 은 `error` 가 있으면 `result` 가 없어야 하므로 가드를 지워도 같다. 명세를 어기는
  서버에 대한 방어로 남기고 주석에 적었다.
- **C3** `⇧⌥F` 의 `needs_editable = false` — `needs_editable` 는 비교 뷰에서만 읽히고 비교 뷰에서는 `formatDocument` 가 먼저 거절한다(S5 B6 과
  같은 등가). `true` 인 것은 뜻이다.
- **C7** `formatDocument` 의 비교 뷰 검사 — `readyClientFor` 가 비교 뷰를 먼저 거절한다(비교 뷰는 서버에 동기화되지 않는다). 정의·호버·시그니처와
  같은 싼 조기 반환.
- **C5·C6** 알림 번역 둘이 바뀜 — 판정자가 `t()` 로 같은 표를 읽어 **동어반복**이었다. `tIn(.en/.ko)` 의 글자(「discarded」·「버렸」·「rejected」·
  「거부」)를 직접 재도록 고쳐 사살.

### 8.2f LSP 2단 ⑤ — WorkspaceEdit 적용 규칙과 심볼 이름 바꾸기 (2026-09-19, 계획 공격 뒤의 사용자 결정)

**계획 공격이 드러낸 것.** ① `WorkspaceEdit` 는 기능이 아니라 **응답의 모양**이다 — 파일 하나의 `TextEdit[]`(§8.2e)을 파일 단위로 넓힌 것.
그러므로 새로 서는 규칙은 「여러 파일」에서만 생기는 넷이다: 전부 검증 뒤 적용(하나라도 틀리면 전체 거부) · 열려 있지 않은 파일 · 저장 ·
여러 파일 되돌리기. 파일 안의 규칙(정렬·겹침 거부·revision·undo 하나·caret 보존)은 §8.2e 를 그대로 쓴다. ② 입력 UI 는 이미 있다 —
탭·pane·파일 트리의 **인라인 rename**(`RenameTarget`·`rename_input`·IME·모달 라우팅). 심볼 rename 은 그 대상 하나를 더하고 상자를
심볼 자리에 띄우는 것뿐이다. ③ 첫 소비자는 rename — 요청 하나, 결과가 WorkspaceEdit, UI 는 입력 하나. code action 은 목록 UI 가 더
필요해 다음. ④ **레퍼런스는 열어서 확인했다**(VS Code 소스, MIT — 동작만; 적대적 검증으로 앞선 추정 셋이 틀렸다):
`files.refactoring.autoSave`(기본 true)는 「관련된 dirty 작업 사본 **전부**」를 저장하되 **두 파일 이상일 때만**이고, 한 파일이면 dirty 로
둔다; rename 되돌리기는 rename 을 다시 돌리지 않고 **적용 때 만든 역편집**을 되감으며, 닫힌 파일도 내용 해시가 같으면 되돌린다;
revision 은 `documentChanges` 의 `version` 이 있을 때만 검사한다(clangd 의 `changes` 맵에는 검사가 없다). ⑤ Neovim·Helix 는 버퍼로
열어 두고 저장을 사용자에게 맡기는데 「저장 안 된 버퍼 ↔ 서버 불일치」가 반복 이슈다 — 이 계약은 VS Code 쪽을 따른다(§1.1).

**사용자 결정(2026-09-19)**: 저장 정책은 **VS Code 그대로**(두 파일 이상이면 관련 파일 전부 저장, 한 파일이면 dirty) · `Undo Rename`
명령은 **이 조각에** 포함.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **트리거** | `rename_symbol` — `F2`(편집기 컨텍스트 ⑶ 기능키, 파일 트리가 초점일 때의 `F2` 와 겹치지 않는다 — 키 문서 전수 대조) · 팔레트 「Editor: Rename Symbol」. 서버가 없거나 `renameProvider` 가 없으면 무동작 | VS Code `editor.action.rename` |
| **입력 상자** | 기존 인라인 rename 의 새 대상 `RenameTarget.symbol{surface, offset, revision}` — caret 아래 **낱말**(식별자: 글자·숫자·`_`·비ASCII)을 씨앗으로, 낱말 첫 글자 셀 아래 팝업(`popup_box` `below_flip_up`, 호버 상자와 같은 간격)에 `input_box`(끝 caret). `Enter` 확정 · `Esc` 취소 · 비었거나 같은 이름이면 요청 없이 닫는다. 모달이라 열린 동안 문서는 안 바뀐다 | `prepareRename` 은 하지 않는다 — 상자를 즉시 띄우고, 못 바꾸는 자리는 서버의 오류 응답을 알림으로 낸다 |
| **요청** | id `5e8+seq`, `textDocument/rename{position, newName}`. 보내기 전 밀린 didChange 를 먼저(`flushDocument`). 한 번에 하나 — 새 요청이 앞 것을 대체(§8.2e 와 같다) | |
| **응답 모양** | `changes`(uri → TextEdit[]) 와 `documentChanges`(TextDocumentEdit[] — 같은 uri 는 이어 붙인다) 둘 다 받는다. `CreateFile`·`RenameFile`·`DeleteFile` 이 하나라도 있으면 **전체 거부** + 알림. `file:` 이 아닌 uri 도 전체 거부 | 반만 적용된 rename 은 컴파일되지 않는 코드다 |
| **검증 → 적용** | 먼저 **모든 파일**을 검증하고 하나라도 틀리면 **아무것도 적용하지 않는다**: root 밖(`withinNavRoot`) · 열린 문서의 revision(그 문서를 든 모든 Term: 서버가 마지막으로 본 `sent_version == notifications.lsp_version`, `documentChanges.version` 이 있으면 그것도 같아야) · 읽기 전용 · `toChanges` 의 겹침/모양 · 열려 있지 않은 파일은 읽어서(§3.5 의 `openPath` — UTF-8·BOM·CRLF 보존, 상한 §8.2a) 같은 검증. 그 다음 적용: 열린 Term 은 L2 `history_forward.Prepared`로 본문·Undo를 준비하고, 공유 뷰 게시와 경로·역연산 기록까지 모든 파일에서 확보한 뒤 반영한다(서로 다른 정본마다 undo 하나; 같은 State의 연결 뷰는 한 번 적용), 열려 있지 않은 파일은 메모리에서 적용해 저장 경로(`writeDocumentBytes` — 외부 변경 검사)로 쓴다 | §3.6 · VS Code 보다 엄격한 revision(`changes` 맵에도 검사) |
| **저장** | 관련 파일이 **두 개 이상**이면 열린 Term 도 `saveDocument` 로 저장한다(열려 있지 않은 파일은 늘 저장 — 버퍼가 없다). **한 파일**이면 저장하지 않고 dirty 로 둔다 | VS Code `files.refactoring.autoSave` 기본(2026-09-19 사용자 결정) |
| **기록** | 적용에 성공한 WorkspaceEdit 하나를 세션이 든다: 이름·파일마다 {경로, **역연산**(`delta.apply` 가 돌려준 것, 텍스트 소유), 적용 직후 **내용 해시**}. 새 rename 이 성공하면 갈아 끼운다. 되돌리기는 이 기록 위에 선다 | VS Code 의 역편집 보관과 같은 원리 — 되돌리기는 서버에 다시 묻지 않는다 |
| **`undo_workspace_edit`** | 팔레트 「Editor: Undo Last Rename」(기본 chord 없음). 기록의 **모든 파일**을 먼저 검증: 열린 Term 은 내용 해시가 기록과 같아야(그 뒤 편집·`⌘Z` 가 있었으면 다르다), 열려 있지 않은 파일은 디스크를 읽어 같아야. 하나라도 다르면 **전체 거부** + 알림(「{0} 이 바뀌어 되돌릴 수 없습니다」). 전부 같으면 역연산을 같은 길로 적용(열린 Term 은 같은 사전 준비 경로 — 그것도 undo 하나, 파일은 쓰기) + 같은 저장 정책. 성공하면 기록을 비운다 | VS Code 는 어긋난 파일에서 「이 파일만」을 묻는다 — 첫 조각은 보수적 부분집합 |
| **`⌘Z`** | Term 의 `⌘Z` 는 종전대로 **그 문서만** 되돌린다(§3.3). 그러면 기록의 해시가 어긋나 `Undo Rename` 은 거부된다 — 뜻이 맞다(이미 손으로 되돌린 파일을 다시 되돌리면 두 번 되돌아간다) | |
| **알림** | 성공 「{0}개 파일에서 이름을 바꿨습니다」 · 서버 오류 「이름을 바꿀 수 없습니다 — {0}」(서버 message) · 낡음 「문서가 바뀌어 결과를 버렸습니다」 · root 밖 「루트 밖 파일이 있어 적용하지 않습니다 — {0}」 · 거부 「적용할 수 없는 편집입니다 — {0}」(파일 연산·겹침·읽기 전용·읽기 실패) · 되돌림 「{0}개 파일의 이름 바꾸기를 되돌렸습니다」 · 되돌릴 것 없음 | |
| **하지 않는 것** | `prepareRename` · 미리보기 · `⌘Z` 에서 여러 파일 확인창 · 「이 파일만 되돌리기」 · redo · `CreateFile`/`RenameFile`/`DeleteFile` · 서버 발 `workspace/applyEdit`(§8.1 기본 거부 그대로) · code action · `annotations`/`changeAnnotations` | 다음 조각 |

**응답의 출처와 수명.** 요청 번호는 서버별 연결에 속하므로 같은 seq만으로 다른 Client의 응답을
받지 않는다. 라우터가 넘긴 실제 Client가 요청 문서의 현재 primary Client와 같아야 하며 surface·문서
객체·저장 대상 epoch도 같아야 한다. 살아 있는 요청의 다른 Client 응답은 대기/알림/편집을 바꾸지 않는다.
문서가 닫히거나 Save As로 대상이 바뀌면 낡은 대기를 취소하고 결과를 적용하지 않는다. 실제 판정과
증거 범위는 [응답 출처 계획](plans/rename-response-origin.md)을 따른다.

**할당 실패 보존.** 준비 실패는 오류로 반환하며 본문·선택·revision·기존 Undo/Redo와 이전 작업 기록을 보존한다.
기록 경로·역연산·저장 bytes도 반영 전에 준비하므로, 편집 뒤 기록 할당 실패로 되돌릴 수 없는 적용을 남기지 않는다.
`undo_workspace_edit`도 같은 정본의 공유 뷰를 한 번만 적용한다. 동일 본문 편집의 revision·Undo 계약은 유지한다.
디스크 쓰기는 기존대로 파일별이며 전원 손실까지 포함한 원자적 다중 파일 트랜잭션은 아니다.
쓰기 실패 시 이미 적용한 파일만 기록하고, 미적용 문서의 자동 저장은 시도하지 않는다.
준비는 문서 사본을 유지하므로 대상 본문 크기에 비례하는 추가 메모리를 사용한다.

**적대적 검증(2026-09-19, 1~4회차 · 변이 44)**: 1회차 순수 12 → 0 · 2회차 적용 규칙·rename 상태 19 → 1 · 3회차 배선 13 → 1 · 4회차 재실행 2 → 1(선언한 등가).
- **B17** 확정 때의 revision 검사 — 처음엔 「모달이라 닿을 수 없다」고 봤는데 메뉴바 `⌘Z` 는 rename 이 chrome 모달이 아니라 막히지 않는다
  (`dispatchAppAction(.editor_undo)` 경로). 상자를 열고 문서를 되돌린 뒤 확정하면 요청이 나가지 않아야 한다(`RNM1`) — 판정자를 더해 사살.
- **C4** `F2` 의 `needs_editable = false` — `needs_editable` 는 비교 뷰에서만 읽히고 그때는 `startAtCaret` 이 먼저 거절한다(S5 B6·§8.2e C3 과 같은
  등가). `true` 인 것은 뜻이다.
- 가짜 서버의 결함도 판정자가 잡았다: `RENAMECREATE` 가 `changes` 맵 모드에서는 파일 연산을 싣지 못해 rename 이 적용됐다 — 파일 연산은
  `documentChanges` 에만 실릴 수 있으므로 그 표식은 그 모양을 강제한다.

**관측점**: `LSJ9`(순수: rename 요청 id·newName·capability·오류 message) · `WSE*`(순수: `WorkspaceEdit` → 파일별 edits — `changes`·`documentChanges`
합치기·version·파일 연산 거부·`file:` 아님 거부·모양) · `RNM1`(제품 경계: 가짜 서버 — `F2` 로 낱말이 씨앗인 상자, 이름을 치고 `Enter` → 열린 문서와
**열려 있지 않은** 이웃 파일이 함께 바뀌고 저장되며 기록이 선다 · `undo_workspace_edit` 가 둘 다 되돌린다 · 디스크가 바뀐 뒤의 되돌리기는
전체 거부 · 낡은 revision 전체 거부 · root 밖 전체 거부 · 파일 연산 전체 거부 · 서버 오류 알림 · `Esc` 는 요청 없음 · 한 파일이면 dirty) ·
`RNM2`(제품 경계: capability 없는 서버에는 `F2` 가 상자를 열지 않는다).

**상자가 붙은 낱말이 화면 밖으로 굴러가면 낱말을 되돌린다(2026-10-08, 적대적 검증의 재현 뒤 사용자 결정).** 휠은 이 상자에 막히지 않는다
(인라인 rename 은 chrome 모달이 아니다 — B17 의 메뉴바 `⌘Z` 와 같은 축). 낱말을 굴려 보내면 앵커(`refreshAnchor`)가 없어 상자가 사라지는데
`rename` 은 남아, **친 글자가 보이지 않는 상자에 쌓였다**(재현: 화면 맨 위 줄 261 · 친 글자 「addQ」). 이름 없는 문서 저장 상자의 `U2F` 와
같은 결함이고 같은 고침이다 — 스크롤을 막거나 상자를 취소하지 않고 **낱말을 화면 안으로 되돌린다**(「그 낱말을 보면서 새 이름을 정한다」가
이 상자의 뜻이다). 되돌리는 것은 caret 이 아니라 **낱말 첫 글자**다(`revealOffsetForRenameBox` — 스크롤 규칙의 단일 출처
`revealPrimaryCaret` 을 그 자리에 caret 을 잠깐 두고 부른 뒤 선택을 되돌린다). 상자는 그려진 행에서 앵커를 재므로 **다음 프레임**에 돌아온다.
판정자 `RNM4`(가짜 서버 — 굴린 뒤 되돌아옴 · 선택 불변 · caret 이 낱말 밖이어도 낱말 · 친 글자는 상자로).

**상자가 붙은 문서가 화면에서 사라지면 상자를 취소한다(같은 날, 위 고침의 적대적 검증에서 재현).** 메뉴바 `⌘T`·`⌘⇧]` 도 이 상자에 막히지 않는다
(`runAction` 의 `anyOverlayOpen` 에 인라인 rename 이 없다). 탭을 옮기면 숨은 문서의 **지난 프레임 행**에서 앵커가 서서 상자가 **다른 탭 위**에
그려졌고, 친 글자는 보이지 않는 문서의 상자로 갔다 — Enter 면 그 문서에서 이름 바꾸기가 확정된다(재현: `active_tab=1` · 상자 열림 · 「addQ」).
tick 이 오버레이를 짓기 전에 「그 문서가 보이는 자리(활성 탭·그 pane 의 앞 Term)에 있나」를 묻고 아니면 **취소**한다(`closeIfDocHidden` —
클릭-어웨이와 같다. 확정이 아니다). 탭·pane 안 Term 전환·닫기 어느 길이든 그 하나로 묻고, 이름 없는 문서 저장 상자도 같다.
판정자 `RNM5`(탭 이동·돌아와도 안 되살아남·같은 pane 의 앞 Term 전환 — 요청 없음) · `U2G`(이름 없는 문서 — 이름이 안 붙는다).

**앱이 포커스를 잃어도 확정하지 않는다 · 파일 드롭은 취소다(같은 날, 셋째 적대적 검증에서 재현).** 인라인 이름 편집의 「포커스 상실 = 확정」
([tabs-splits-layout](tabs-splits-layout.md))이 이 상자에도 걸려 있었다 — 클릭-어웨이만 취소로 고쳐져 있었고(적대적 16회차), 앱 포커스
상실(`trySetFocused(false)` — ⌘Tab·Spotlight·다른 앱 창 클릭)과 파일 드롭은 **확정**이었다. 재현: 상자에 `Z` 까지 친 채 포커스만 잃자
「addZ」 로 rename 이 나가 문서가 바뀌었다(요청 0 → 1). 이제 앱 포커스 상실은 상자를 **그대로 두고**(확정은 바깥 효과, 취소는 친 이름을
잃는다 — 돌아온 사용자는 이어 친다) 조합 중이던 글자만 입력에 접는다. 파일 드롭은 클릭과 같이 **취소**다 — 클릭과 드롭이 함께
`renameFocusMoved` 하나를 부른다. 이름 없는 문서 저장 상자도 같다. 판정자 `RNM6`(요청 없음 · 상자와 이름이 남음 · 조합이 접힘 · 이어 침 ·
Esc 는 취소) · `U2H`(이름 없는 문서 — 포커스 상실에 파일이 안 생김 · 터미널 탭 드롭은 취소).
상자를 그대로 두면 그사이 문서가 바뀔 수 있다(앱을 떠난 동안의 외부 편집). 그때 Enter 는 B17 대로 요청을 보내지 않는데, 예전에는 **상자만
조용히 닫혀** 이름이 바뀐 줄 알았다 — 이제 「문서가 바뀌어 이름 바꾸기 결과를 버렸습니다」(`rn_stale`)를 알린다(`RNM7` · `RNM1` 의 B17 단언).

**상자 안을 누르는 것은 클릭-어웨이가 아니다(같은 날, 넷째 적대적 검증에서 재현).** 마우스 down 이 「상자 안인가」를 묻는 자리가 없어 상자 안
(caret 을 옮기려는 자연스러운 누름)도 클릭-어웨이 = 취소였고 친 이름을 잃었다(재현: 상자 줄 가운데 누름 → `rename_alive=false`). 이제 상자
안(보이는 테두리 — 사방 `modal_padding_px` 까지, `rename_client.boxContains`)의 누름·끌기·뗌은 상자가 소비하고 상자는 그대로다. 아래 편집기의
caret 도 안 움직인다. ~~눌린 자리로 상자 caret 을 옮기는 것은 하지 않는다~~ → 아래 「누른 자리로 caret」(같은 날 후속). 판정자 `RNM8`
(안·테두리는 남음 · 편집기 caret 불변 · 이어 침 · 밖은 취소) · `U2I`(이름 없는 문서 저장 상자).

**메뉴바로 찾기·팔레트를 열면 상자를 내린다(같은 날, 다섯째 적대적 검증).** 설정은 열 때 상자를 내렸지만(`toggleSettings` — 적대적 7회차)
찾기(`⌘F`·찾아 바꾸기)·팔레트(`⌘⇧P`)는 안 내려, 키는 그쪽이 받는데 상자는 그 **위**에 남아(오버레이를 모으는 순서상 rename 이 뒤다)
입력 자리가 둘로 보였다. 이제 셋 모두 열 때 `closePopupRename`(취소)을 부른다. 판정자 `RNM9`(메뉴바 경로 `runAction` 셋 — 요청 없음).

**누른 자리로 상자 caret 을 옮긴다 · 서버가 없으면 알린다(같은 날 후속).** 상자 안 왼쪽 버튼 누름은 그 자리로 caret 을 옮긴다(`placeCaretAt`).
위치는 **그리는 쪽의 역함수**(`rename_box.caretOffsetAt`)가 정한다 — 상자 왼쪽 + 좌패딩 1칸에서 글이 시작하고, 길면 `tailWindow` 의 꼬리만 보이므로
잘린 바이트를 더한다. 글자 묶음 경계 중 누른 칸에 가장 가까운 곳이고 같으면 뒤다(`TextField.caretAtColumn` 과 같은 규칙). `TextField.caretAtColumn`
을 쓰지 않는 이유는 그쪽이 텍스트 필드 자신의 가로 스크롤로 그린 글의 역이라서다 — 이 상자는 그렇게 그리지 않는다. 선택은 지운다(상자는 선택을
그리지 않는다). **조합 중이면 옮기지 않는다**(입력기가 든 자리와 갈린다). 오른쪽 버튼·끌기는 소비만 한다. 또 확정 때 요청을 **보내지 못하면**
(상자가 열린 동안 서버가 죽거나 다시 뜨는 중 — 앱을 떠난 동안 상자가 남으므로 생길 수 있다) 상자만 조용히 닫지 않고 「언어 서버가 준비되지 않아
이름을 바꿀 수 없습니다」(`rn_no_server`)를 알린다. 판정자 `RNB5`(순수 — 좌패딩·가운데 같으면 뒤·끝 너머·넓은 글자·꼬리 창) · `RNM10`(제품 —
옮기고 이어 침·끝 너머·오른쪽 버튼·조합 중) · `RNM11`(서버가 rename 을 못 하게 된 뒤 확정 — 요청 없음·알림).

**이름 없는 문서 저장 상자도 오버레이 프레임을 세운다(2026-10-09, 사후 적대적 검증의 실제 앱 캡처).** 상자는 오버레이 프레임
(`buildChromeOverlayPrep`) 안에서만 그려지고, 제품 tick 은 `overlayFrameNeeded` 가 참일 때만 그 프레임을 짓는다. 그 판정이 rename 중 **심볼만**
세서, 다른 오버레이(알림 등)가 없으면 ⌘S 뒤 상자가 **안 그려졌다** — 친 글자는 보이지 않는 상자로 갔다(같은 순간 알림이 떠 있으면 보였다).
U2 판정자들이 `refreshCaretAnchor`·`buildChromeOverlayPrep` 을 직접 불러 그 관문을 지나지 않아 못 봤다. 이제 `.untitled_save` 도 센다.
판정자 `U2J`(다른 오버레이 없이 관문이 참 · 그 관문으로 지은 프레임에 친 이름이 실림 · Esc 뒤 관문이 내려감).

**관문은 그리는 출처마다 서야 한다 — 판정자가 대조한다(같은 날 후속).** 같은 결함이 세 번째였다: 보내기 헬퍼(send-selection-to-agent ·
「그리기 — 게이트가 둘이다」), 이 상자, 그리고 대조하며 찾은 **마커 이미지 프리뷰의 실패 안내 글자**(배경·테두리는 프레임 조립이 그리지만 글자는
오버레이 프레임에만 실려, 다른 오버레이가 없으면 「풀 수 없습니다」가 안 그려졌다 — 이제 `marker_preview_open.failed` 도 센다). `overlayFrameNeeded`
는 손으로 쓴 목록이라 출처가 늘 때 함께 늘어야 한다. 판정자 `OVF1`(소스)이 `buildChromeOverlayPrep` 의 그리기 호출을 **전부** 세고, 호출마다 관문
(`overlayFrameNeeded` · `anyOverlayOpen`)에 그 상태를 묻는 말이 있는지 본다 — 표에 없는 새 호출이면 실패하므로, 새 오버레이를 더하는 사람은
관문을 세우고 표에 한 줄을 적게 된다. `OVF2` 는 마커 실패 안내를 제품 관문으로 잰다(정상 프리뷰는 관문을 세우지 않는다).
사후 적대적 검증이 OVF1 의 구멍 둘을 찾아 막았다: ⑴ 관문 어디든 그 말이 있으면 통과해 `anyOverlayOpen` 의 **좁은** `find.open`(포커스 있을 때만)이
`overlayFrameNeeded` 의 넓은 `chrome_host.find.open` 을 대신했다 — 그 줄을 지워도(포커스 없는 찾기 막대가 사라진다) 아무것도 안 잡았다. 이제 찾기는 넓은
조건을 요구하고 `OVF3` 이 동작으로도 잰다. ⑵ 주석 속 말도 셌다 — 이제 관문은 주석을 걷고 보며, `overlayFrameNeeded` 가 `anyOverlayOpen()` 을 부르는지도 묻는다.
**OVF1 은 말이 있는지만 보므로 조건을 좁히는 변경(`X and false`)은 동작 판정자만 잡는다.** 관문 조건 열 개를 하나씩 좁혀 보니
`find_secondary.open`·`key_hints.visible` 은 아무것도 안 잡았고 `anyOverlayOpen()` 은 하나(SV6b)만 잡았다. 그래서 `OVF4` 가 관문을 지나는 오버레이
(팔레트·설정·확인창·알림·우클릭 메뉴·알림 패널·피커 넷·단축키 배지)를 하나씩 열어 **다른 오버레이 없이 관문이 서고 · 그 프레임에 무언가 실리며 · 닫으면
내려가는지** 재고, 비교 뷰 둘째 찾기 막대는 실제 비교 뷰가 있어야 그려지므로 `DCOL17`(editor/diff.zig)이 열을 바꿔 둘째만 남긴 자리에서 잰다.

### 8.2g LSP 2단 ⑥ — 자동완성 ①-a: LSP 완성 팝업 (2026-09-19, 계획 공격 뒤의 결정)

자동완성 응답 대기는 그 문서에 결합된 주 서버가 종료될 때만 해제한다. 같은 문서를 연
보조 서버나 다른 root의 종료는 유효한 주 서버 응답과 합쳐진 후속 입력을 지우지 않는다.
종료 시점에는 proc가 이미 없어 `boundClientFor`로 결합을 확인하며, 새 요청과 응답은
기존 `readyClientFor` 검사를 유지한다.

대기 중 트리거는 같은 surface의 것만 후속 요청 하나로 합친다. 다른 문서로 활성화한 뒤
명령이나 타이핑 트리거가 오면 기존 대기를 cancel하고 새 문서를 요청한다. 순수 선택은
L2 `completion_ops.requestDisposition`, 취소·전송과 실제 surface 조회는 host가 소유한다.
예전 원본의 늦은 결과는 기존 seq/클라이언트 검사로 버린다.

표시 중인 목록도 명령·키를 소비하기 전에 현재 활성 surface와 원본을 대조한다.
다르면 triggerManual은 이전 cancel 뒤 현재 원본의 요청을 계속하고 handleKey는 cancel 후
false를 돌려 현재 편집기가 Enter/Tab 등을 처리하게 한다. L2 sourceMatches가 동일성
판정을 소유하며 같은 원본의 문서 패널 토글과 확정은 그대로다. 다음 frame이 먼저
목록을 숨겨 주리라고 가정하지 않는다.

행 클릭은 키보드 Enter를 합성하지 않는다. mouseDown의 기존 문서 패널 우선·패딩·행 hit와
보이는 원본 검사를 지난 뒤 키보드와 공통인 acceptSelected transaction을 호출한다.
split에서 다른 pane에 focus가 있어도 명시적으로 클릭한 보이는 행은 그 원본에 적용하며,
별도의 pane focus 이동은 추가하지 않는다. 숨겨지거나 닫힌 원본의 오래된 행은 취소한다.
키보드는 계속 현재 활성 원본을 검사한다.

Save As가 새 저장 대상을 실제 adopt한 뒤에는 같은 surface와 primary라도 이전 URI의
자동완성 transaction을 종료한다. save/as의 성공한 문서별 적용 loop가 모든 공유 view/window에
onSaveTargetChanged를 전달한다. 같은 원본의 목록 대기만 해제하고 같은 표시/resolve만 hide해
다른 문서의 새 대기를 보존한다. 취소나 쓰기 실패, adopt 전에는 종료하지 않는다.

같은 원본의 상세 정보 요청(resolve)도 주 서버 종료 시 대기를 해제한다. 미리 읽기 항목은
미해결 상태를 유지해 다음 Enter에서 재요청하며, 이미 Enter로 확정을 기다리던 항목은
기존 cancel로 입력·이력을 바꾸지 않고 취소한다. 서버 종료나 재시작은 import 없는 부분
확정을 허용하지 않는다. auxiliary/다른 root의 종료는 유효한 상세 요청을 유지한다.

semantic·inlay·symbols·fold_lsp·highlight의 문서별 대기도 같은 주 서버 결합을 따른다.
종료 시 `releaseWaiting`은 primary와 `boundClientFor`의 일치를 확인한 뒤 기존 L2
`lsp_requests.release`를 호출한다. 다른 root나 auxiliary 종료는 대기를 바꾸지 않는다.

**계획 공격이 드러난 것.** ① 팝업의 **UI 계약은 이미 있다**([native-editor-ui §8.2](native-editor-ui.md) — 공통 규칙 넷 + 로컬 필터·`isIncomplete`·
「고르면 §3.6 으로」·ghost text 는 별개). 이 절은 그 계약 위에 **언제 묻고·무엇을 어떻게 고르고·어떻게 적용하는가**만 정한다(호버 §8.2b 와
같은 분업). ② 규칙 4 「목록은 `dropdown.zig` 의 팝업 부분」은 **그대로 쓸 수 없다** — 그 팝업은 enum 값 위젯이라 `_`→`-` 표시 변환, 창 없는
전체 행, `below_clamp`(뒤집지 않음 — 규칙 2 위반), 항목 하나의 라벨만 안다. 기하는 `popup_box` 가 단일 출처가 됐으므로(§8.3 의 선례 —
「신규로 남은 것은 줄 배치와 자체 스크롤뿐」) 완성 목록도 같은 꼴로 선다: `chrome/components/suggest_box.zig` = `popup_box` + 창 행(상한
10) + 선택 강조 + `label`/`detail` 두 열. ③ 적용은 §3.6 세 번째 소비자 — `textEdit`(접두사 교체) + `additionalTextEdits`(자동 import)가
**한 delta**(#3794 의 길). 응답 뒤에도 타이핑이 이어지므로 offset 이 밀린다 → 아래 「적용」이 그 규칙을 든다. ④ 편집기 헬퍼 상자는 프레임에
**하나**다(`buildChromeOverlayPrep` 의 if-else — 처음 근거였던 「오버레이 raster 가 상자 하나」는 2026-10-10 에 풀렸다, `chrome-strategy.md` §5.3;
규칙은 남는다) — 완성 팝업이 뜨는 프레임에는 호버·시그니처 상자가 안 그려지고(상태는 남는다 — 닫히면 `refresh`
가 다시 세운다), 호버 tick 은 팝업이 열린 동안 열지 않는다. ⑤ 스니펫은 받지 않는다 — `snippetSupport = false` 로 선언하면 서버가 평문
`insertText` 를 보낸다(clangd 실측: `add` 만).

**레퍼런스(동작만).** VS Code: 식별자 글자를 치면 뜬다(`editor.quickSuggestions` 기본 on, 지연 10ms), 서버의 `triggerCharacters` 로도, `⌃Space`
로도(mac). `↑↓` 고르기, `Enter`/`Tab` 확정, `Esc` 닫기, 나머지 키는 편집기로. 접두사가 비면 닫힌다. `insertMode = insert`(교체 범위는
`textEdit` 의 insert 범위). 필터는 fuzzy — 첫 조각은 **접두사**(대소문자 무시)로 두고 fuzzy 는 다음.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **트리거** | ⑴ `insertText` 의 마지막 글자가 **식별자 글자**(글자·숫자·`_`·비ASCII)면 `triggerKind=1`(설정 `editor.quick-suggestions`, 기본 `true`) · ⑵ 서버의 `completionProvider.triggerCharacters` 에 있으면 `triggerKind=2`(설정과 무관) · ⑶ `trigger_suggest` — `⌃Space`(ETX4 ⑷ — 터미널 Term 에서는 NUL 로 PTY 로 간다)·`⌥Esc`(⑴), 팔레트 「Editor: Trigger Suggest」. 서버가 없거나 `completionProvider` 가 없으면 무동작 | VS Code 기본 셋 |
| **요청** | id `6e8+seq`, `textDocument/completion{position, context}`. 보내기 전 `flushDocument`. 한 번에 하나 — 대기 중 트리거는 `dirty` 로 응답 뒤 한 번 더(§8.2d 와 같다). 낡은 seq 는 버린다 | |
| **낱말** | 요청 때 caret 앞 식별자 구간 `[word_start, caret)` 이 접두사. 응답이 `textEdit` 을 들면 그 범위의 `start` 가 `word_start` 를 이긴다(서버가 `.` 뒤 같은 자리를 안다) | LSP `textEdit.range` |
| **목록** | `CompletionList{isIncomplete, items}` 또는 `CompletionItem[]`. 항목: `label`·`filterText`(없으면 label)·`sortText`(없으면 label)·`insertText`/`textEdit.newText`(없으면 label)·`detail`·`preselect`·`additionalTextEdits`. **로컬 필터** = 접두사(대소문자 무시)로 `filterText` 시작; **정렬** = 대소문자까지 맞는 접두사가 먼저(구현이 되먹인 것 — clangd 실측: `pri` 에 index 의 `•PRId16` 매크로가 sortText 로 `printf` 를 앞서 창을 채웠다; VS Code 는 자기 fuzzy 점수를 sortText 앞에 둔다), 그 안에서 `sortText`, 같으면 label; `preselect` 가 있으면 그것을 처음 선택. 창 10행, 선택은 창을 따른다 | ui §8.2 「필터링은 로컬」 |
| **타이핑 중** | 문서가 바뀌면 프레임마다 접두사를 다시 잰다(`[word_start, caret)`). caret 이 `word_start` 앞이거나 다른 줄이면 **닫는다**; 접두사가 바뀌었는데 `isIncomplete` 면 다시 묻는다(응답이 목록을 갈아 끼운다); 필터 결과가 0 이면 닫는다(다음 글자로 다시 뜬다) | ui §8.2 |
| **키** | 열린 동안 `↑`/`↓` 선택(창 이동), `Enter`/`Tab` 확정, `Esc` 닫기 — 셋만 소비한다. 나머지는 편집기로(타이핑하면서 좁혀진다). 화살표 `←→`·마우스 caret 이동·입력을 받는 다른 오버레이(토스트·포커스 없는 찾기 막대 제외 — §8.2g)·rename·문서 재로드는 닫는다. **보이지 않는 목록은 확정하지 않는다** — 응답은 왔지만 프레임이 아직 상자를 세우지 않았으면 `Enter`/`Tab` 은 편집기로 흘린다(구현이 되먹인 것: 캡처 실측에서 그 사이의 키가 보이지도 않은 첫 항목을 넣었다; VS Code 도 위젯이 보일 때만 받는다) | ui §8 규칙 3 |
| **적용** | 주 편집 = `[word_start, caret)` → `newText`(멀티 커서면 커서마다 — §8.2g-f)(§3.6 — `applyEditAsOne` 하나) + `additionalTextEdits`. **응답 뒤 문서가 바뀌었으면** `additionalTextEdits` 는 전부 `word_start` 앞에서 끝날 때만 함께 적용한다(커서 하나면 타이핑은 `word_start` 뒤에서만 일어나므로 그 앞의 offset 은 그대로다 — 멀티 커서는 앞쪽 커서도 치므로 편집 경로가 그 offset 을 함께 민다, §8.2g-f) — 아니면 그 항목의 additional 은 버린다(카운터). 적용 뒤 caret 은 `newText` 끝(커서마다). 멀티 커서는 처음엔 primary 만이었다(다른 커서를 접었다) → §8.2g-f 에서 커서마다 | §3.6 「자동 import 가 딸린 완성 하나도 undo 하나」 |
| **하지 않는 것** | 스니펫(`$1` 탭스톱) · fuzzy 필터 · `completionItem/resolve`(문서 지연 로드) · 문서 패널 · kind 아이콘(§8.2g-e 에서 함) · commitCharacters · 버퍼 단어 fallback·스니펫·경로 완성(①-b) · ghost text(§4) · `itemDefaults` · 멀티 커서(§8.2g-f 에서 함) · `PageUp/Down` | 다음 조각 |

**적대적 검증(2026-09-19, 1~5회차 · 변이 46)**: 1회차 순수·chrome 18 → 0(무효 3 → 유효로 재실행) · 2회차 상태 기계 18 → 5(무효 4 → 재실행) ·
3회차 배선 10 → 1 · 4회차 재실행 13 → 4 · 5회차 재실행 2 → 0. 판정자를 더해 사살한 것 여섯, 등가 1, 죽은 가드 1 제거:
- **B5** 대기 중의 트리거를 잊는다 — 대기(seq 55)를 손으로 세우고 글자를 치면 안 보내고 `dirty`, 응답 뒤 한 번 더(`CMP1`).
- **B9** caret 이 다른 줄로 가도 안 닫힌다 — 프로그램적으로 caret 을 옮기고 프레임을 돌리면 닫혀야 한다(그 검사가 없으면 접두사 슬라이스가 **패닉**한다 —
  방어이자 뜻).
- **B14** 응답 뒤 문서가 바뀌어도 낱말 뒤의 additional 을 적용한다 — 가짜 서버에 `fake_tail`(다음 줄 머리에 `// tail`)을 더해, 그대로면 함께·바뀌었으면
  버림을 잰다.
- **B16** `textEdit.start` 가 낱말 시작을 못 이긴다 — 가짜 서버에 `.` 뒤 `arrow_fix`(`x.` 부터 덮어 `x->m`)를 더해 잰다.
- **B8v** 접두사가 같아도 매 프레임 다시 세어 선택이 초기화된다 — `↓` 뒤 프레임을 돌려도 선택이 남아야 한다.
- **B12v** 수정자 chord 에도 안 닫힌다 — 처음 둔 `⌘→` 판정자는 화살표 갈래가 어차피 닫아 헛것이었다 → caret 을 안 옮기는 `⌥Z` 로.
- **B17** 낱말 밖 글자 검사 = **거의 등가**(접두사 필터가 먼저 0 으로 닫는다) — 서버가 `a(` 로 시작하는 filterText 를 낼 수 있어 방어로 남기고 주석.
- **C10** 호버의 완성 가드 — `notePointer` 에 둔 것은 앞서 세워 둔 `pointer_valid` 를 못 막았고(3회차 생존), `tick` 에 두니 `notePointer` 것은 등가가
  됐다(4회차 생존) → `tick` 하나만 남겼다.

**관측점**: `LSJ10`(순수: 완성 요청 id·context·capability 의 triggerCharacters·`snippetSupport=false`) · `CPL*`(순수: 목록 파싱 두 모양·필터/정렬/preselect·
`changesFor` — textEdit 범위/insertText/label 폴백·additional 합침·겹침 거부·인코딩) · `SGB*`(chrome: 창 10행·선택 강조·뒤집기·두 열) · `CMP1`(제품 경계:
가짜 서버 — 식별자 글자로 열리고 접두사로 좁혀지며 `↓`·`Enter` 로 고르면 접두사 교체 + import 한 줄이 **undo 하나**; `Esc`; `.` 트리거; `isIncomplete`
재요청; 접두사가 비면 닫힘; `⌃Space`; 설정 끄면 타이핑 트리거만 꺼짐; 낡은 응답; 팝업이 뜬 프레임엔 시그니처 상자 없음) · `CMP2`(capability 없음).

**안 그려진 헬퍼 상자는 포인터를 받지 않는다(2026-10-09, 적대적 검증의 재현 뒤 결정).** 완성 목록·호버(시그니처) 상자는 다른 오버레이가 있으면
그 프레임에 **안 그려지지만 상태는 남는다**(위 「한 상자」 · `buildChromeOverlayPrep` 의 `draws.items.len == 0` — 2026-10-10 부터 포커스 없는
찾기 막대만 있으면 함께 그린다, 아래 「포커스 없는 찾기 막대와는 함께 그린다」). 그런데 포인터 처리기
(`completion_client.mouseDown`·`hover_client.mouseDown`·두 `wheel`)는 `mouse()`·`scrollWheel` **맨 앞**에서 돌아, 보이지 않는 상자가 포인터를
받았다 — 완성 목록이 열린 채 F2 로 연 이름 상자 안을 누르자(둘은 같은 낱말 아래라 겹친다), 또 메뉴바로 연 팔레트 안을 누르자 **문서에 완성이
들어갔다**(재현 둘 다 `doc_changed=true`). 숨은 호버 상자는 그 자리의 휠·누름을 삼켰다. 이제 `buildChromeOverlayPrep` 이 「이번 프레임에 그렸나」를
상자마다 남기고(`editor_suggest_hidden`·`editor_hover_box_hidden`), 네 처리기는 `AppSession.editorHelperTakesPointer` 가 참일 때만 돈다 —
안 그려졌으면 받지도 삼키지도 않는다. 보내기 헬퍼는 이미 모달 분기를 다 지난 자리에서 받으므로 해당 없다. **상태는 지우지 않는다** — 오버레이가
닫히면 목록이 다시 그려지고 다시 받는다(그 사이의 낡은 목록을 닫는 것은 따로다). 판정자 `HELP1`(이름 상자 — 문서 그대로·상자 caret 이 옮겨짐) ·
`HELP2`(팔레트 — 문서 그대로·닫으면 다시 받음) · `HELP3`(호버 휠 — 숨은 상자를 안 굴림) · `HELP4`(소스 — 네 자리 모두 게이트).

**입력을 받는 오버레이 아래의 헬퍼는 닫는다(같은 날 후속 — 위의 「상태는 지우지 않는다」를 바꾼다).** 세 헬퍼(자동완성·시그니처·호버)의
`refresh` 는 오버레이가 있으면 스스로 닫으려 했지만(자동완성은 `anyOverlayOpen or rename`, 시그니처·호버는 `anyOverlayOpen`), `refresh` 는 **다른
오버레이가 없을 때만**(2026-10-10 부터는 포커스 없는 찾기 막대만 있을 때도) 불려 그 갈래에 닿지 않았다. 그래서 숨은 낡은 목록·호버가 오버레이를 닫은 뒤 다시 떴다 — F2 상자를 Esc 로 닫으면 F2 전의 완성
목록이, 메뉴바로 연 팔레트를 닫으면 그 전의 호버가. 이제 판정을 하나로 모으고(`AppSession.editorHelpersSuppressed` = `anyOverlayOpen` 또는 인라인
rename) tick 이 오버레이를 짓기 전에 세 헬퍼를 닫는다(VS Code 도 팔레트를 열면 완성 목록을 닫는다). 호버 tick 도 그 판정이 참이면 새 호버를 묻지
않는다 — 이름 상자가 열린 채 포인터가 낱말에 머물면 요청이 나갔다. 보내기 헬퍼는 일부러 남긴다(고른 것이 그대로라 다시 떠야 한다 — send-selection
§6.2). 판정자 `HELP5`(F2 뒤 Esc — 다시 안 뜸) · `HELP6`(팔레트 — 닫아도 다시 안 뜸) · `HELP7`(호버) · `HELP8`(시그니처) · `HELP9`(상자 동안 호버 요청 없음).
**닫지 않는 두 갈래**(같은 날 적대적 검증): ⑴ **지나가는 토스트는 닫는 이유가 아니다** — 닫는 판정은 `anyModalOverlayOpen`(토스트 제외)이다.
타이핑 중 비동기 토스트 하나에 완성 목록이 닫히면 안 된다(VS Code 도 알림에 목록을 안 닫는다 · `HELP12`). 그리지 않는 판정과 호버를 묻지 않는 판정은
토스트를 포함한 채다. ⑵ **확정 보류(§8.2g-b `pending_accept`) 중인 자동완성은 닫지 않는다** — 사용자가 Enter 로 고른 것이라 닫으면 그 확정이
사라졌다(첫 구현의 결함). 응답이 오면 additional과 함께 한 번에 넣고(`HELP10`), 최종 5초 시한을 넘기면
`acceptPendingOnTimeout`이 본문·Undo를 보존하고 취소한다(`HELP11`). 오버레이 아래에서도 tick이 같은 판정을 부른다.
Enter 때 문서 revision과 선택을 고정하고, 그 뒤 편집·선택 변경·오류·취소에는 적용하지 않는다.
초기 분석 중 resolve가 늦어지는 실제 Rust 사례에서 300ms 뒤 이름만 넣던 경로가 import를 잃고 분석 재시도를 유발했다.
사용자 승인(2026-10-27)으로 부분 확정을 제거했다. [원자적 완성 확정 계약](editor-completion-commit.md)을 따른다.

**포커스 없는 찾기 막대와는 함께 그린다(2026-10-10).** 헬퍼는 다른 오버레이가 그려지면 안 그려졌는데, 찾기 막대는 입력 포커스를 뺀 채 열려 있을
수 있다. 실제 경로는 **찾기를 연 채 프로젝트 검색 도크를 열고(⇧⌘F) 도크 검색 입력에서 Esc 를 누르거나 결과를 여는 것**이다 — 도크를 열면 찾기
막대는 남고 입력 포커스만 빠지고(`search/dock.zig` `open`), Esc·결과 열기(`search/navigation.zig` `reveal`)가 도크 입력을 풀어 키가 편집기로 간다
(포커스 없는 찾기는 모달이 아니라 Esc 가 도크로 간다).
편집기 **클릭**은 도크 입력을 풀지 않고(제품 결함 후보 — `mouse()` 의 `focusWorkspaceInput` 갈래는 `focus_owner` 가 workspace 가 아닐 때만), 찾기
입력에 포커스가 있는 채로는 편집기 클릭이 삼켜진다(`ChromeHost.handlePointer` — 비교 뷰 제외). 그때 치면 완성 목록이 **상태만 서고 안 그려졌고**, `handleKey` 의 ↑↓ 는 상자가 열렸는지 안
보고 소비해 **보이지 않는 목록이 ↑↓ 를 먹었다**(caret 51 → 51). 이제 그려진 것이 **포커스 없는 찾기 막대뿐**이면 세 헬퍼도 그린다 — 정확히는
`collectDraws`(토스트·확인창·찾기 막대 1·2) 뒤로 붙은 draw 가 없고 입력·메시지를 가진 오버레이(`anyOverlayOpen` — `collectDraws` 몫으로는 토스트·
확인창·포커스 있는 찾기)가 없을 때다. 그 조건이 빠지면 헬퍼 `refresh` 가 불려 `editorHelpersSuppressed` 로 목록을 **닫는다** — 토스트는 닫는 이유가 아니고(위 ⑴), 확정
보류는 tick 이 일부러 남겨 둔 것이라(⑵) 닫으면 Enter 로 고른 항목이 사라졌다(적대적 검증 2026-10-10 — 첫 구현이 이 조건을 「죽은 조건」으로 보고
뺐다가 되살렸다; `FINDH5`). 헬퍼는 찾기 막대 뒤에 모여 위에 그려지고, 둘 다 컴포넌트가 정한 픽셀에 선다(계약 `chrome-strategy.md` §5.3, 실측은
`ML6` 주석). 겹치면 뒤 패널이 앞 글자를 가리는 규칙(#4228)이 덮는다 — 호버·시그니처 상자도, 완성 목록도(§8.2g-e 부터 자기 패널 quad 를 낸다; 그전에는
행마다 불투명한 배경이 painter 순서로 덮었다). 포인터가 찾기 막대가 **가린 자리**에 머물면 그 아래 낱말의 호버를 묻지 않는다(`find.visibleContains` — 패딩까지, 함께 그리게 되면서 드러난
결함, `FINDH6`). 막대 **위를 누르면**(패딩 띠 포함) 그 클릭은 막대의 것이다 — 뒤 편집기로 안 내려가고 찾기 입력이 포커스를 받는다(`find_ops.unfocusedFindPointer`
— 예전에는 주인이 없어 가려진 글자로 캐럿이 옮겨졌다, `FINDH7`, 2026-10-15). 비교 뷰의 두 막대(`diffFindPointer`)도 같은 보이는 막대로 잰다(`DCOL10b`).
다른 곳에서 시작한 드래그의 이동·뗌은 막대가 가져가지 않는다. VS Code 도 찾기 위젯이 열린 채 편집기에서 치면 완성 목록을 띄운다. 비교 뷰에서는 헬퍼 셋이 열리지 않아(완성·시그니처·호버가 diff
를 거절한다) 둘째 찾기 막대와 함께 그려지는 일은 없다. 보내기 헬퍼는 바꾸지 않았다(다른 오버레이가 있으면 안 그린다 — 기존 정책). 판정자
`FINDH1`(완성 — 함께 그려짐·찾기 글자와 목록 글자가 각자 컴포넌트 픽셀·↓ 는 목록) · `FINDH2`(호버 — 함께 그려짐) · `FINDH3`(시그니처 — 함께
그려짐) · `FINDH4`(찾기 입력으로 포커스 — 닫힘) · `FINDH5`(확정 보류 중 찾기 열기 — 보류가 살아 300 ms 뒤 들어감) · `FINDH6`(막대가 가린 아래 패딩
— 호버를 안 묻고, 막대를 닫으면 같은 점에서 묻는다) · `HELP12`(토스트 프레임도 목록을 안 닫는다) · `FINDH7`(막대 위 누름 — 패딩 띠·바꾸기 줄 포함 —
은 막대의 것) · `DCOL10b`(비교 뷰 두 막대의 패딩 띠) · app_session 「포커스 없는 찾기 막대 위에서 터미널 선택 드래그를 놓아도 드래그가 끝난다」.
남은 한계: ① 보이지 않는 목록이 키를 받는 갈래가 남는다 — 보내기 헬퍼가 그려진 프레임(그때는 헬퍼가 안 그려진다) · 서버 응답 직후 상자가 서기 전의
틈 · 낱말 자리가 스크롤로 화면 밖(`anchorAt` null). ↑↓ 는 상자 상태를 안 보고, Enter·Tab 의 가드 `suggest_box.open` 도 안 그린 프레임에 남아 있어
부족하다 — 방어를 둔다면 `editorHelperTakesPointer(.suggest)` 를 봐야 한다. ② 헬퍼가 찾기 막대의 카운터·`.*`·바꾸기 줄을 덮을 수 있고, 덮인 자리의
클릭은 보이는 헬퍼가 받는다(그림과 일치 — 막대를 쓰려면 헬퍼를 닫는다). ③ 목록이 뜬 채 도크 검색 입력으로 포커스가 가면 목록이 남는다(찾기 막대
없이 도크만 열 때와 같다). ④ 편집기 **클릭**은 도크 검색 입력을 풀지 않는다(제품 결함 후보, 별건).

#### 8.2g-b 자동완성 ①-b — 버퍼 단어·병합·fuzzy·resolve·kind (2026-09-19, 계획 공격 뒤의 결정)

**계획 공격이 드러낸 것.** ① ui §8.2 는 「LSP 가 없다고 자동완성이 없는 상태가 되지는 않는다」를 **요구**한다 — ①-a 뒤 서버 없는 파일(Markdown·셸·
설정)은 타이핑해도 아무것도 안 떴다. ② 출처가 둘이 되면 병합 규칙이 필요하다 — 같은 label 은 LSP 것이 이기고(detail·textEdit 이 있다), 지금 치는
낱말 자체는 후보가 아니다. ③ 필터는 fuzzy 가 관례(VS Code) — `prtf` 가 `printf` 를 찾아야 한다; 점수는 ①-a 의 「대소문자 맞는 접두사 우선」을
포함해야 한다(그 판정자가 그대로 살아야 한다). ④ rust-analyzer 는 `additionalTextEdits`(자동 import)를 `completionItem/resolve` 로 **지연**해 낸다 —
확정 뒤에 resolve 하면 import 가 별도 편집이 되어 §3.6 「자동 import 가 딸린 완성 하나도 undo 하나」가 깨진다. VS Code 는 **강조된 항목을 미리
resolve** 해 확정 때는 대개 끝나 있다 → 같은 방식. ⑤ 단어 스캔은 문서 전체를 훑는다 — 상한을 두고 재야 한다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **버퍼 단어** | 문서의 식별자 run(글자·숫자·`_`·비ASCII, 숫자로 시작하지 않음)을 **첫 등장 순**으로 중복 없이 모은다(상한: 앞 1 MiB · 2,000 개). 지금 치는 낱말(`[word_start, caret)`)은 뺀다. 첫 조각은 글자 부류 분할 — §5.3 트리의 토큰 경계는 그것이 더 정확한 사례가 잡힐 때 | ui §8.2(「없으면 단순 단어 분할로 저하」) |
| **출처 병합** | 서버가 있으면 LSP 항목 + 버퍼 단어, 없으면 버퍼 단어만. 같은 label(대소문자 그대로)은 LSP 것이 이긴다. 버퍼 단어의 `sortText` 는 `~`+단어(LSP 뒤), kind 는 `text` | ui §8.2 「에디터가 병합한다」 |
| **트리거** | 서버 없이도 식별자 글자면 연다(설정 `editor.quick-suggestions`). 서버 트리거 글자·`⌃Space` 는 그대로. 서버가 없으면 요청 없이 **그 자리에서** 목록이 선다(`isIncomplete` 는 없다) | |
| **fuzzy** | 접두사 문자들이 `filterText` 에 **순서대로 부분열**로 있으면 후보. 점수 = 정확한 접두사(대소문자까지) > 접두사(무시) > 낱말 경계(`_`·camelCase) 일치 > 연속 일치 > 나머지; 같은 점수는 `sortText`, 그다음 label. 빈 접두사는 전부 | VS Code 의 순서와 같은 축 |
| **resolve** | `completionProvider.resolveProvider` 면 **강조된 항목**(선택이 바뀔 때·목록이 열릴 때)을 `completionItem/resolve`(id `9e8+seq`, 항목 JSON 그대로)로 미리 푼다. 응답의 `additionalTextEdits`·`insertText`/`textEdit`·`detail` 을 항목에 합친다. 확정 때 아직 안 풀렸으면 응답을 기다렸다 **한 번에** 적용한다(undo 하나).Enter 때 문서·revision·선택을 고정하며 변경·오류·취소 또는 최종 5초 시한에는 원문을 보존한다. 낡은 seq·다른 항목의 응답은 버린다 | 위 ④ · §3.6 |
| **kind** | LSP `CompletionItemKind` → 한 글자(`f` 함수/메서드/생성자, `v` 변수/필드/상수, `t` 타입(클래스·구조체·인터페이스·enum), `k` 키워드, `m` 모듈, `s` 스니펫, `p` 속성, `w` 버퍼 단어, ` ` 그 밖) — label 앞 열. **§8.2g-e 부터 화면에는 글자 대신 그 글자가 고르는 아이콘**(글자는 플랫폼↔컴포넌트 사이 값으로 남는다) | VS Code 의 아이콘 자리 |
| **하지 않는 것** | 스니펫·경로 완성 · ghost text · 문서 패널(resolve 의 `documentation` 은 받아 두기만) · §5.3 트리 토큰 경계 · commitCharacters | 다음 |

**관측점**: `CPL4`(순수: 버퍼 단어 수집 — 순서·중복·숫자 시작·상한·치는 낱말 제외) · `CPL5`(순수: 병합 — 같은 label 은 LSP 승·sortText·kind) · `CPL6`(순수: fuzzy — 부분열·
점수 순서·①-a 의 대소문자 우선이 그대로) · `CPL7`(순수: kind 글자) · `LSJ12`(순수: resolve 요청·capability·응답 합치기) · `CMP3`(제품 경계: 서버 없는 파일 —
타이핑으로 버퍼 단어 목록이 뜨고 좁혀지고 확정된다) · `CMP4`(제품 경계: 가짜 서버 — 강조 시 resolve → 확정은 undo 하나; 확정 때 미해결이면 응답 뒤 한 번에; `RESOLVESTALL`
이면 시한 뒤 원문·Undo 보존; 병합 목록에서 같은 label 은 LSP 것).

**구현이 계약에 되먹인 것.** ① **fuzzy 는 서버가 준 목록 안에서만** — 서버는 제 필터로 거른 목록을 낸다(clangd 실측: `prf`·`prtf` 에 `printf` 를 내지
않았다). 버퍼 단어는 우리가 전부 들고 있으므로 fuzzy 가 온전히 닿는다(캡처: `prf` → `w prefer_tab`). 서버 목록에 fuzzy 를 더 넓히려면 서버에 다시
묻는 길(`isIncomplete`)뿐이고, 그것은 서버의 몫이다. ② **resolve 는 한 번에 하나** — 열릴 때 강조된 항목(preselect)의 resolve 가 아직 날아가는 중에
강조가 옮겨지면, 새 항목의 resolve 는 그 응답이 온 뒤 이어 나간다(`onResolveResponse` → `resolveHighlighted`; 낡은 응답은 버린다). 확정이 그 사이에
오면 기다리던 것을 버리고 강조된 항목의 resolve 를 새로 보낸 뒤 기다린다. ③ 가짜 서버의 「답하지 않는 resolve」 표식은 `RESOLVESTALL` — `…HANG` 으로
지으면 didChange 의 `HANG` 표식(서버째 멈춤)에 먼저 걸려 클라이언트가 재시작 상태로 간다(CMP4 첫 판에서 겪었다).

**실 rust-analyzer 실측(2026-09-20 — 사용자 요청: 「못 잰 것」을 재라).** `rustup component add rust-analyzer` 로 설치해 잰 것 둘. ① **요청 id** —
처음 `6e9+seq` 짜리 completion 은 응답이 아예 없었다(§8.2a id 표: i32 로 고쳤다). ② **resolve 의 모양** — 가짜 서버가 모사한 대로다: 목록의 항목은
`data` + `filterText: HashMap` + `textEdit`(치던 `HashMa` 구간) + `kind: 22`(Struct → `t`) 만 들고 오고 `additionalTextEdits`·`detail` 은 없다;
`completionItem/resolve` 응답에 `additionalTextEdits: [{0:0-0:0, "use std::collections::HashMap;\n\n"}]` 과 `detail`·`documentation` 이 온다.
캡처: 강조되자 resolve 가 나가 detail 이 행에 서고(`t HashMap(use std::collections::HashMap)  HashMap<{unknown…`), 확정 하나로 첫 줄 `use …;` 와
`HashMap` 이 함께 들어간다(`MARU_FORCE_SUGGEST=accept`). 곁가지 셋: label 이 `HashMap(use std::collections::HashMap)` 인 것은 우리가 `labelDetailsSupport`
를 안 내 서버가 import 경로를 label 에 접은 것(filterText 로 걸러 fuzzy 는 `HashMap` 을 본다) · 워크스페이스 로드 전(~1.3 s)의 completion 은 오류가 아니라
`result: null` 이라 목록이 안 서고 다음 글자에서 다시 묻는다(로딩 상태는 `experimental/serverStatus` — 다음) · `isIncomplete` 는 늘 true(flyimport).

**적대적 검증(2026-09-20, 1~5회차 · 변이 59)**: 1회차 순수 25 → 2 · 2회차 상태 기계 25 → 10 · 3회차 배선 6 → 1 · 4회차 재실행 6 + 새 변이 2 → 1 ·
5회차 재실행 1 → 0. 판정자 보강 일곱, 죽은 가드·중복 3 제거, 등가 4:
- **A5** 단어 스캔의 1 MiB 상한 — 개수 상한만 재고 있었다 → `CPL4` 에 1 MiB+1 짜리 run 뒤의 단어가 안 보이는 판정자.
- **A13** 같은 점수면 짧은 filter 우선 — `CPL6` 에 `a_b` › `a_b_long`.
- **B6** 열릴 때 강조 항목을 미리 푼다 — `CMP4` 가 키 없이 나간 resolve 를 센다(가짜 서버는 치는 낱말 `laz` 자체도 내고 그것이 첫 행이다).
- **B9** 풀린 항목은 다시 묻지 않는다 — `↓↓` 뒤 요청 수 그대로.
- **B17** 과거 300ms 부분 확정은 2026-10-27에 제거했다. `CMP4`·`CPLpending`은 옛 300ms 경계의 원문 보존과 최종 5초 경계의 취소를 독립 리터럴로 검사한다.
- **B19** 접두사가 바뀌어 강조가 옮겨지면 키 없이 푼다 — `laz` → `y` 로 lazy_import 만 남을 때 resolve 가 나간다.
- **B23/B23v** `words_only` 는 서버 목록이 설 때 지운다 — 처음엔 `hide` 와 `onResponse` 둘에 있어 판정자가 어느 쪽도 못 봤다 → `installItems` 하나로 모으고 앞 흔적을 심어 잰다.
- **B18** 타임아웃 뒤 `resolved` 표시 = 죽은 코드(accept 는 안 보고 hide 가 비운다) → 제거. **B25** words_only 의 isIncomplete 가드 = 죽은 가드(`incomplete=false` 로 선다) → 제거. **B21** Enter 의 둘째 `resolve_item == idx` = 첫 가드가 보장 → 제거(첫 가드를 빼면 죽는다 — B26).
- 등가로 남긴 것: **B10**(못 보내면 `resolved` 표시 — Enter 는 어차피 적용한다, 되묻지 않게 하는 표시) · **B22**(hide 의 `pending_accept` 초기화 — 설치가 다시 지운다) · **C2**(error 응답의 `result` 는 없다 — 둘 다 실은 서버 방어).

#### 8.2g-c 자동완성 ①-c — labelDetails (2026-09-20, 계획 공격 뒤의 결정)

**계획 공격이 드러낸 것.** ① §8.2g-b 실측에서 rust-analyzer 의 행이 `t HashMap(use std::collections::HashMap)  HashMap<{unknow…` 로 잘렸다 — 우리가
`labelDetailsSupport` 를 안 내서 서버가 import 경로를 **label 에 접어** 보낸 것이고(LSP 3.17 `CompletionItemLabelDetails`), 그 긴 label 이 detail 칸을 먹었다.
② 선언하면 무엇이 오는지 **실측**(rust-analyzer 1.96.1 · clangd): rust-analyzer 는 `label: "HashMap"` + `labelDetails{detail: "(use std::collections::HashMap)",
description: "HashMap<{unknown}, …>"}`(description = 타입, resolve 뒤의 `detail` 과 같은 글), clangd 는 `label: " printf"` + `labelDetails{detail: "(const char *, ...)"}`
+ `detail: "int"`(description 없음 — 반환형은 `detail`). 즉 `labelDetails.detail` 은 **label 바로 뒤에 붙는 꼬리**(시그니처·import 표시)이고 오른쪽 열은
`description` 이 있으면 그것, 없으면 `detail` 이다. ③ VS Code(MIT, 동작만 — `suggestWidgetRenderer.ts`·`suggest.css`): 왼쪽 = label + `label.detail`(옅게),
오른쪽 = `label.description`(85%·옅게); 위젯 430px 고정 안에서 **오른쪽이 먼저 접히고**(`flex-shrink: 4`, `max-width: 70%`) 그래도 넘치면 왼쪽도 `…`. 우리는
등폭 상자라 칸으로 같은 뜻을 세운다. ④ 필터·정렬·병합·resolve 는 건드릴 것이 없다 — filterText 는 그대로고(rust-analyzer `HashMap`, clangd `printf`) 버퍼 단어는
labelDetails 가 없다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **capability** | `initialize` 에 `completionItem.labelDetailsSupport: true`. 선언했으면 **반드시 그린다** — 서버가 label 에서 뺀 것을 우리가 안 그리면 정보가 사라진다 | LSP 3.17 |
| **파싱** | `labelDetails.detail` → `label_detail`, `labelDetails.description` → `description`(둘 다 없을 수 있다). `filter`·`sort`·`insert` 규칙은 그대로 | ② |
| **행** | kind 열 + label + **label_detail(옅게, 간격 없이)** + 간격 2 + **오른쪽(옅게, 우측 정렬)** = `description` 있으면 그것, 없으면 `detail`. resolve 가 `detail` 을 채우면 오른쪽이 바뀐다(description 이 없을 때). kind 열은 처음 ` k `(3칸) → §8.2g-e 부터 패딩 1 · 아이콘 2 · 간격 1 | ③ · clangd 의 `int` 는 detail 이다 |
| **폭** | 좌패딩 1 + kind 열 + 간격 1 + (label + label_detail) + (오른쪽 있으면 간격 2 + 오른쪽) + 우패딩 1, 상한 60 — kind 열은 처음 1칸, §8.2g-e 부터 아이콘 2칸 | §8.2g 와 같은 상한 |
| **접기(넘칠 때)** | ① 오른쪽을 먼저 접되 **16칸 아래로는 안 접는다**(오른쪽이 16칸보다 짧으면 그 길이까지) → ② 그래도 넘치면 label_detail 을 `…` 로 → ③ 그래도 넘치면 label 을 `…` 로. 오른쪽이 없으면 label_detail → label 순. 상자가 문턱보다도 좁으면(화면 clamp) label 4칸을 남기고 오른쪽은 있는 만큼 | ③ 의 「오른쪽 먼저, 그래도 넘치면 왼쪽도」 — 등폭 상자에서 비례 대신 문턱 |
| **색** | label 은 `surface_fg`, label_detail·오른쪽은 `muted_fg`(run 별 role — lowering 은 run 의 색이 이긴다). §8.2g-e 가 일치 글자(accent)·kind 색을 더한다 | VS Code 의 옅은 두 자리 |
| **하지 않는 것** | 넓히기(드래그·저장) · 옆 문서 패널(②, resolve 의 `documentation` 은 받아 둔 채) · clangd 의 label 접두 정리 — `labelDetailsSupport` 를 내면 clangd 는 include 상태 칸(`•` = include 필요, 공백 = 이미 있음)을 label 머리에 붙여 `f  printf(...)` 로 한 칸 뜬다(캡처 실측; 서버의 것, filterText 는 `printf`) | 다음 |

**관측점**: `CPL8`(순수: labelDetails 파싱 — 둘·하나·없음, filter 는 그대로) · `LSJ14`(순수: initialize 의 `labelDetailsSupport`) · `SGB3`(순수 chrome: label run 과 꼬리 run(§8.2g-e 부터 kind 는 따로 아이콘 op, label 은 일치 여부로 run 이 나뉜다)·
색 역할 · 폭 계산 · 접기 순서 셋 — 오른쪽 16 문턱 → label_detail → label) · `CMP5`(제품 경계: 가짜 서버가 labelDetails 를 실은 항목 — 행에 꼬리와 오른쪽이 서고 description 이 detail 을 이기며, labelDetails 없는
항목은 꼬리가 없고, 폭은 label+꼬리) · `CMP3`(버퍼 단어 행에는 꼬리도 오른쪽도 없다) · `CMP4` ⑵(resolve 뒤 detail 이 오른쪽에 선다 — description 없는 항목).

**적대적 검증(2026-09-20, 1~3회차 · 변이 27)**: 1회차 순수·chrome 19 → 2 · 2회차 제품 8 → 1 · 3회차 재실행 1 → 0. 판정자 보강 하나, 등가 둘:
- **A18** 그리기가 fold 의 label 값을 쓴다 — `fold` 만 재고 그림은 안 쟀다 → `SGB3` 에 60칸을 넘는 label 행(`…` 이 서고 오른쪽 1칸이 산다).
- **A9** 문턱 계산의 안쪽 `@min(right_w, 16)` = 등가(바깥 `@min(right_w, …)` 이 이미 묶는다) → 뺐다. **B8** 빈 꼬리를 복사해도 0 바이트라 등가 — 「빈 것은 복사하지 않는다」는 뜻을 위해 남긴다.

#### 8.2g-d 자동완성 ①-d — 옆 문서 패널 (2026-09-20, 계획 공격 뒤의 결정)

**계획 공격이 드러낸 것.** ① §8.2g-c 뒤에도 긴 꼬리·설명은 60칸 안에서 `…` 로 접힌다 — 전문을 읽을 자리가 없다. ② VS Code(MIT, 동작만 —
`suggestWidgetDetails.ts`·`suggestWidget.ts`·`suggestController.ts`): 패널 = **`detail`(코드 머리) + `documentation`(마크다운)**, 자리는 **동 → 서 → 남/북**
순으로 들어가는 첫 자리, 토글은 mac `⌃Space`(위젯이 보이고 강조 항목이 있을 때 — 없을 땐 같은 키가 `triggerSuggest`), 펼침 상태는 프로필 저장
(`expandSuggestionDocs`, 기본 false), 미해결 항목은 250 ms 뒤 「Loading…」, 드래그로 넓힐 수 있다. ③ 우리가 이미 가진 것: 마크다운 축소
`session/editor/hover_text.reduce`(호버 §8.2b 가 쓴다), 줄 상자 `hover_box`(줄 배치·행 스크롤·폭 80/행 12 상한), `popup_box`(세로 배치 — **옆 배치가
없다**). ④ `initialize` 의 completion `documentationFormat` 이 `["plaintext"]` 라 서버가 문서를 평문으로 준다 — 패널을 세우면 호버처럼 마크다운을 받아
같은 축소를 쓴다(`Item` 은 아직 `documentation` 을 안 읽는다; resolve 로도 온다 — `resolveSupport` 에는 이미 있다).

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **내용** | `detail` 줄(코드) → 빈 줄 → `documentation`(문자열 또는 `MarkupContent.value`) 을 `hover_text.reduce` 로 줄들. 둘 다 없으면 패널이 없다. `documentationFormat: ["markdown", "plaintext"]` | ② · ③ |
| **자리** | 목록 상자의 **오른쪽**(간격 1칸, 위 맞춤) → 안 들어가면 **왼쪽** → 그것도 안 되면 **아래**, 그것도 안 되면 **위**(`popup_box.placeBeside`). 네 방향 모두 workspace 안쪽 한 셀을 남긴다(§8 팝업 규칙) | ② 의 동→서→남/북 |
| **크기** | `hover_box` 와 같다 — 폭 = 가장 긴 줄 + 좌우 1칸(상한 80), 높이 = 줄 수(상한 12), 긴 줄은 자르고 넘치는 줄은 행 스크롤(휠, 패널 안에서만) | ③ |
| **토글** | 목록이 열려 있고 강조 항목이 있으면 `⌃Space`(=`trigger_suggest`) 는 **패널 토글**, 아니면 지금처럼 목록 열기. 펼침 상태는 **앱 세션 동안 기억**한다(닫았다 다시 열어도 그대로) — 디스크 저장은 다음(설정 저장 층의 결정) | ② 의 같은 키 |
| **강조 따라가기** | 강조가 바뀌면 패널도 그 항목으로. 항목이 미해결이면(resolve 가 나가 있음) 강조 뒤 **250 ms** 가 지나야 `…` 한 줄(로딩)을 세우고, 응답이 오면 갈아 끼운다 — 250 ms 안에 오면 로딩 줄은 안 보인다 | ② 의 250 ms |
| **닫힘** | 목록이 닫히면 패널도(줄은 비운다, 펼침 상태는 남는다). 패널은 키를 가로채지 않고(모달 아님) 포인터는 패널 안 휠만 | §8.2b 「모달 아님」과 같다 |
| **하지 않는 것** | 드래그 넓히기 · 링크 클릭 · 펼침 상태 디스크 저장 · `documentation` 이 없는 항목의 resolve 재시도 | 다음 |

**구현이 계약에 되먹인 것.** ① §8.2g ⑻b 「수정자 키는 목록을 닫는다」에 예외 하나 — `trigger_suggest` 로 풀리는 chord(`⌃Space`·`⌥Esc`, 키바인딩
표로 판정)는 닫지 않고 흘려 `triggerManual` 이 토글한다(닫고 다시 열면 토글이 설 자리가 없다). ② 실측(rust-analyzer `HashMap`): 문서는 원문이
줄바꿈된 채 오고(hard wrap) 우리는 80칸에서 자른다 — 랩 없음은 호버와 같은 결정. clangd 의 `documentation` 은 문자열 `From <stdio.h>`.
③ 패널 줄은 강조 항목마다 다시 세우되 풀린 뒤에는 `docs_ready` 로 한 번만(프레임마다 축소하지 않는다) — 풀리기 전엔 참이 될 수 없으니 resolve 응답에서 따로 내리지 않는다.

**관측점**: `CPL9`(순수: `documentation` 파싱 — 문자열·MarkupContent·없음, resolve 로 합치기) · `PBX1`(순수: `placeBeside` — 동·서·남·북과 clamp) ·
`SGD1`(순수 chrome: 패널 줄·자리·스크롤) · `CMP6`(제품 경계: 가짜 서버 — `⌃Space` 토글, 강조 따라가기, 로딩 줄 250 ms, 응답 뒤 detail+문서, 닫힘, 세션
기억, 패널 안 휠).

**적대적 검증(2026-09-20, 1~4회차 · 변이 38)**: 1회차 순수·chrome 17 → 0 · 2회차 제품 20 → 3(+무효 1, 디스크가 차서 6개는 3회차로) · 3회차 재실행 8 → 3 ·
4회차 재실행 4 → 0. 판정자 보강 다섯, 등가 하나:
- **B3** 접혀 있으면 풀린 항목이라도 줄을 안 세운다 — 미해결일 때만 재면 접힘과 미해결이 겹쳤다(픽스처가 개념을 갈라야 한다).
- **B7** 풀린 뒤 한 번만 세운다 — 프레임을 더 돌려도 `docs_built` 그대로.
- **B18·B19·B20** 휠 배선·패널 안 클릭·강조 이동 시 스크롤 0 — 클라이언트를 직접 부르면 배선을 빼도 초록이었다 → **제품 진입점**(`scrollWheel`·`mouse`)으로.
- **B11** resolve 응답에서 `docs_ready` 를 내리는 줄 = 등가(풀리기 전엔 참이 될 수 없다) → 뺐다.

**적대적 검증 반복(2026-09-20, 5~8회차 · 새 변이 30 — 사용자 요청 「3회 반복」)**: 5회차 경계값 10 → 8 · 6회차 제품 상태 10 → 6 · 7회차 배선·자료
모양 10 → 7 · 8회차 재실행 17 → 0. 앞 네 회차가 「넉넉한 사례」만 재고 있었다 — 경계·상태 구석·그리기 순서가 통째로 비어 있었다. 판정자 보강 열넷,
죽은 것·등가 여섯:
- **C1~C4** `placeBeside` 의 네 경계(동 `x+w == 우측`, 서 `== 좌측`, 남 `== 하단`, 북 `== 상단`) — 딱 맞으면 그 자리다(`PBX1`).
- **C5·C10** 스크롤 값이 넘치면 마지막 창 / 음수는 0 에서 묶는다 — 안 묶으면 슬라이스 **패닉**·언더플로(방어이자 뜻, `SGD1`). **C6** 빈 줄은 op 을 안 낸다.
- **C7** 패널의 오른쪽 경계는 밖 · **C8** 폭 상한 80 은 `hover_box.size` 의 것(`SGD1`).
- **D1** 로딩 줄은 하나뿐 · **D2** 상자가 아직 안 섰으면 `⌃Space` 는 토글이 아니라 다시 묻기(「보이지 않는 목록」 규칙의 연장) · **D4** 휠 델타 0 은 무동작 ·
  **D8** 줄 색은 `surface_fg` · **D9** detail 없는 문서 항목(가짜 `arrow_fix` 에 문서를 실었다)은 빈 줄 없이 문서부터(`CMP6`).
- **E2·E10** host 가 목록 행 뒤에 패널 quad 를, 목록 상자 **위 맞춤·오른쪽 한 칸**에(host 판정자 새로 — 2026-10-10 부터 패널은 목록과
  다른 draw 다: 칸 위상이 대개 달라 한 draw 면 패널 글자가 칸으로 밀렸다, `chrome-strategy.md` §5.3·`SGD3`) · **E3** value 없는 MarkupContent 는 문서 없음(`CPL9`).
- 등가·죽은 것: **D7** 토글 뒤 `docs_item = null`(접히면 `refreshDocs` 가 비우고 펼칠 땐 이미 비어 있다) → 뺐다 · `docs_loading` 필드는 읽는 곳이 없어 뺐다 ·
  **E5**(같은 문서 재복사 — 누수 아님) · **E7**(닫히면 줄이 비어 앞 가드 둘은 방어) · **E9**(토글의 `metal_dirty` — 키 경로가 세운다) · **E1** 은 주석만 바꾼 무효 변이.

#### 8.2g-e 자동완성 ①-e — 디자인 시스템 목록 (2026-10-10)

**드러난 것.** ① 목록만 디자인 시스템 밖이었다 — 우클릭 메뉴·팔레트·호버·문서 패널은 둥근 **패널 quad**(rich lowering 이 사방 패딩 12px·그림자를
단다) 위에 서는데, 목록은 행마다 불투명한 fill(선택 `tab_active_bg`, 나머지 `tab_hover_bg`)을 깐 직사각형이라 편집기 위에 「회색 띠 묶음」으로
보였다(사용자: 「자동완성 UI 좀 이쁘게」·「디자인 시스템 컴포넌트」). ② kind 가 한 글자(`f`·`v`·`t`…)라 무엇인지 읽히지 않았다(§8.2g 「하지 않는
것: kind 아이콘」). ③ fuzzy 가 무엇을 맞췄는지 보이지 않았다 — `prtf` 가 `printf` 를 왜 찾았는지 화면이 말하지 않는다. VS Code(MIT, 동작만 —
`suggestWidgetRenderer.ts`)는 kind 아이콘 + 일치 글자 강조를 쓴다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **패널** | 첫 op 는 **직각** 패널 quad(`surface_bg` + `focus_accent` 테두리 · 그림자 — `independent_panel` 이라 모서리 0 이어도 GPU 패널). **패딩은 테두리 폭**이라 행이 테두리 바로 안에 붙는다(`suggest_box.panelPadding` → `Quad.panel_padding_px`; 메뉴·확인창의 `modal_padding_px` 12 는 목록에 너무 컸다 — 사용자 지적, VS Code 비교). **모서리를 두지 않는다** — 1배율에서 1px 테두리 + 둥근 모서리는 안티에일리어싱으로 번져 경계선이 흐렸고 촘촘한 목록에 쓸모가 없었다(사용자 지적; 문서 패널은 호버 상자와 같은 둥근 패널 그대로). 행 배경 fill 은 없다 | ① · VS Code `suggest.css`(MIT, 치수만): 위젯은 테두리 1px 뿐 안쪽 여백이 없다 |
| **선택** | 선택 행은 **폭 가득한 셀 배경**(`tab_active_bg` `.fill`) — 직각이라 셀 격자에 그대로 앉고 글자 셀이 그 배경을 지닌다. 기반 토큰(`Tokens.base`, 모서리 0)도 같다 | VS Code: 포커스 행은 목록 폭 가득 |
| **kind 열** | 맨 앞 **아이콘 2칸**(그림은 SVG 안에서 1.25/16 내려 그렸다 — 셀 높이 가운데에 두면 소문자 label 의 x-height 가운데보다 1배율 1.5px 높아 떠 보였다, 사용자 지적)(등록 SVG — `wide_icons` 는 아이콘 op 에만, 사용자 글에는 끈다) · 간격 1(VS Code 는 행 안쪽 2px · 아이콘 16px · 4px — 칸 격자에서 label 이 테두리에서 1배율 25px, VS Code 22px; 아이콘은 SVG 안쪽 여백만큼 테두리에서 떨어진다). kind 글자(`completion.kindGlyph` — 단일 출처 그대로)가 아이콘과 색을 고른다: `f` 함수(`syntax_function`) · `v` 변수(`syntax_property`) · `t` 타입(`syntax_type_name`) · `k` 키워드(`syntax_keyword`) · `m` 모듈(`syntax_tag`) · `s` 스니펫(`syntax_string`) · `p` 속성(`syntax_property`) · `w` 버퍼 단어(`muted_fg` — 확신이 낮은 후보) · 그 밖은 빈 칸. 모양이 kind 를 가르므로 색은 가족만 맞춘다. 아이콘 8종은 Maru 자작(`assets/icons/kind-*.svg`, third-party-licenses) | ② |
| **일치 글자** | 치는 접두사가 맞춘 label 글자를 `accent_bar` 로. 자리는 `completion.matchPositions` — 점수와 **같은 탐욕 걸음**(`fuzzyMatch` 하나)이라 「무엇을 맞췄나」의 규칙이 필터와 하나다. 다만 순위는 `filterText` 로, 강조는 **보이는 label** 로 잰다 — 둘이 같은 대부분의 항목에서는 강조가 순위의 근거 그대로이고, 다르면(서버가 label 을 꾸민 경우) 화면의 글자에 맞춘 강조이며 안 맞으면 강조가 없다. 걸음은 **글자 단위**다(여러 바이트 글자는 바이트 전부가 같아야 — 예전 바이트 걸음은 `나` 를 `난하` 에 흩어 맞췄다; 필터 오탐도 함께 고쳤다). 접혀 사라진 자리와 `…` 는 강조하지 않는다 | ③ |
| **폭** | label + 4(아이콘 2 · 간격 1 · 우패딩 1 — VS Code 행 `padding-right: 10px` 자리) + (간격 2 + 오른쪽), 상한 60 그대로 | §8.2g-c |
| **자리** | 패널이 생겼으므로 `visible_outset_px = panelPadding`(앵커 줄 간격·workspace 경계 여백을 보이는 테두리에서 — `chrome-strategy` §5.4 분류). 보이는 윗단이 앵커 줄 아랫단에 닿는다. 문서 패널은 목록 패딩까지 간격에 더해 **보이는 두 패널이 한 칸** 떨어진다(맞춤 축은 rect 끼리; 문서 패널 자신은 호버 상자와 같은 12px 패딩) | 호버 상자와 같은 규율 |
| **포인터** | 보이는 패널(테두리 포함)이 목록의 것 — 테두리를 누르면 삼키고 고르지도 닫지도 않는다(예전에는 흘려 패널 아래 caret 이 옮겨졌다). 겹클릭의 둘째·셋째 down(kind 4·5)도 목록이 먼저 본다(안 그러면 패널 아래 낱말이 선택됐다). **버튼은 가리지 않는다** — 행 위 우클릭이 그 행을 고르던 기존 동작과 같게, 패딩 우클릭도 삼킨다(편집기 우클릭 메뉴는 목록 밖에서). 문서 패널도 같다(`suggest_docs.contains`) | 그림과 판정이 한 레이아웃 |
| **하지 않는 것** | 행 hover 강조 · 굵게(셀 lowering 이 `Run.bold` 를 안 그린다) · 넓히기 · 멀티 커서 완성(§8.2g-f 에서 함). 기반 토큰 `Tokens.base`(모서리·패딩 0 — 옛 tui)에서는 행을 공백으로 채우지 않아 앞 오버레이(찾기 막대) 글자가 빈 칸으로 비칠 수 있다 — 제품은 늘 rich 토큰이라 잠복(`chrome_theme`) | 다음 |

**관측점**: `SGB2`(직각 패널 quad 가 첫 op · 선택 행만 폭 가득한 셀 배경 · 다른 quad 없음 · 아이콘 op 의 `wide_icons`·색 · label op 은 끔 · 오른쪽 자리) · `SGB3`(접기 —
고정 칸 4 뒤의 쓸 칸) · `SGB4`(kind → 아이콘·색 표 · 일치 run — 접두사·흩어진 부분열·접혀 사라진 자리·여러 바이트 · 직각 패널 · 패널 패딩 = 테두리 폭 · 보이는 패널 포인터·
경계) · `CPL10`(일치 자리 — 점수와 같은 걸음) · `SGD2`·`SGD3`(보이는 두 패널 사이 한 칸 · 목록 draw 는 `independent_panel`) · `ML6`(목록 패널은 **자기 패딩**(1)으로 layer 1 로 커지고 — 찾기 막대는 토큰 12 그대로 — 직각이지만 `independent_panel` 이라 GPU 패널, 선택은 셀 배경) ·
`CMP5`(폭) · `FINDH1`(목록 글자는 `label_col` 뒤) · `CMP7`(제품 경계 — 행마다 다른 일치 자리 · 아이콘 셀 2칸·자리 · 테두리 클릭·겹클릭은 삼키고 고르지도 닫지도 않음 · 패널 바로 밖은 닫음) · Lab 골든 `suggest-list-design-system`(kind 여덟·일치 글자·폭 가득한 선택 행·한글 label — 상자를 셀 배수에 둔 픽스처, `metal-ui-layout-lab.md` 「아이콘은 원점 0 인 셀 격자」).

**적대적 검증(2026-10-10, 1~10회차 · 변이 40 + VS Code 치수 재조정 뒤 8)**: 독립 리뷰어 여섯(문서·판정자 공허함·렌더·상호작용·견고성·새 눈) + 뮤테이션 러너.
47 개를 판정자가 잡고 하나가 남았다. **첫 판은 메뉴와 같은 12px 패딩·안쪽 알약이었는데 사용자가 VS Code 와 비교해 패딩이 다르다고 지적했다** — VS Code 의
`suggest.css`(위젯 안쪽 여백 없음 · 테두리 1px · 행 폭 가득 선택)에 맞춰 패널마다 패딩(`Quad.panel_padding_px`, `ML14`)을 디자인 시스템에 더했다. 결함으로 고친 것:
- **A1** 한글 접두사 오탐 — 걸음이 바이트끼리 맞춰 `나` 가 `난하` 의 바이트 셋에 흩어 맞았다(필터 오탐이 강조로 드러났다) → 걸음을 글자 단위로(`CPL10`).
- **A2** 연속 가산이 바이트 기준이라 한글에서 늘 거짓 → 앞 일치 글자 끝으로 잰다(`CPL10` `x가나zz` › `x가y나`).
- **A3** 잘린 접두사(`\xEB`)가 접두사로 안 잡혔다 → 접두사는 걸음 없이 정한다(`CPL10`).
- **A4** 깨진 UTF-8 에서 run 이 뒤 글자를 쪼개 한 칸 넓게 그려졌다 → 그리는 쪽과 같은 디코더(`SGB4`).
- **A5** label 의 진짜 `…` 가 접힌 표시 `…` 와 바이트로 섞여 강조됐다 → 접힘 여부를 명시(`SGB4`).
- **A6** resolve 뒤 행을 못 세우면 닫았는데, 확정 보류 중이면 그 Enter 가 사라졌다 → 보류면 확정으로 흘린다(판정자 없음 — 할당 실패 주입이 없다).
- **A7** 패딩 겹클릭의 둘째 down(kind 4·5)이 편집기로 흘러 낱말이 선택되고 목록이 닫혔다 → 목록이 먼저 본다(`CMP7`).
- 판정자 보강: 행마다 다른 일치 자리·아이콘 셀 2칸(`CMP7` — 제품 셀 경로), 스크롤된 창의 알약·테두리 폭(`SGB2`), 네 변 포인터·경계 여백 정확값·위로 뒤집힘(`SGB4`),
  i18n 원장(Lab 픽스처 낱말).
- 남은 것: **`matchPositions(it.filter, …)`** — 버퍼 단어와 가짜 서버 항목은 filterText 가 label 과 같아 갈리지 않는다(위 「일치 글자」의 설계 결정; 그런
  항목을 가짜 서버에 넣으면 기존 CMP 판정자의 행 수가 바뀐다). 점수 포화(`*|`)는 수만 글자 접두사에서만 갈려 판정자를 두지 않았다.

#### 8.2g-f 자동완성 ①-f — 멀티 커서 (2026-10-10)

**드러난 것.** ① §8.2g 의 첫 조각은 확정 때 **다른 커서를 접고** primary 에만 넣었다(`clearExtraSelections`) — 커서 셋에서 `wor` 를 치고 Enter 를 누르면
커서 둘이 사라지고 한 곳만 `world` 가 됐다. ② VS Code(MIT, 동작만 — `snippetSession.ts` `createEditsAndSnippetsFromSelections`)는 **커서마다** 넣는다:
primary 가 덮는 앞 글(`overwriteBefore`)과 **같은 글**이 그 커서 앞에 있으면 그만큼 늘려 덮고, 다르면 그 selection 에 넣기만 한다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **자리** | primary = `[start, caret)`(치던 접두사, 또는 서버 textEdit 의 머리). 다른 selection 마다 그 앞 `len` 바이트가 primary 의 덮는 글과 같으면 `[sel.start − len, sel.end)`, 아니면 `[sel.start, sel.end)`(순수 `completion.multiSites`) | ② |
| **겹침** | primary 가 덮는 범위 안의 caret 은 뺀다(그 자리는 primary 편집에 흡수). 다른 자리끼리 겹치면 늘리지 않은 자리로 물러서고, 그래도 겹치면 뺀다(합쳐진 커서라 같은 자리 둘은 없다; primary 와 같은 자리의 길이 0 은 겹침). additional 과 겹치는 커서는 **그 커서만** 놓는다(`completion.conflicts` — `mergeMany` 와 같은 판정). additional 이 **primary** 자리와 겹치면 확정 전체를 하지 않는다(커서 하나일 때와 같다) | 같은 곳에 두 번 넣지 않는다 |
| **한 편집** | additional(자동 import)은 **한 번**, 자리 전부와 함께 `completion.mergeMany` → `applyEditAsOne` 하나 = **undo 하나**(되돌리면 커서도 셋) | §3.6 |
| **caret** | 자리마다 넣은 끝 — 정렬된 목록에서 **그 자리 자신의 항목**까지 길이 차를 쌓아 잰다(`completion.siteEnds`; 같은 시작의 import 가 앞에 적용되므로 「자리 시작보다 앞」으로 세면 빠뜨렸다). 정렬 키는 (start, end) — 맞닿은 넣기(`[k,k)`)가 `[k,m)` 앞에 선다. 놓을 수 없던 커서는 사라지고, 남은 커서는 `mergeCarets` 로 합친다 | §3.2 |
| **offset 밀기** | 목록이 쥔 편집 전 offset(낱말 시작·나가 있는 요청의 낱말 시작·서버 textEdit 머리·additional)을 **모든 편집이 지나는** `shared_edit.applyPrepared`(와 여러 문서 작업의 `history.finish`)가 같은 delta 로 민다(`completion_client.noteDocumentEdit`, `delta.mapOffset`) — 앞쪽 커서에서 친 글자만큼 primary 낱말이 밀리기 때문이다. 나가 있는 요청은 **요청한 뷰**(`waiting_surface`)로 재고, 그 낱말 시작 앞을 고쳤으면 응답의 서버 자리(줄·글자)가 낡았으니 **그 응답을 버리고 다시 묻는다**(`asked_shifted` → `onResponse`; 치는 글자가 `dirty` 로 다시 묻는 것과 같은 길. 머리만 지우면 머리가 낱말 앞인 후위 완성이 엉뚱하게 들어갔다. 다른 줄 편집도 켜는 보수적 판정 — 값은 다시 묻는 것뿐). 낱말 시작 앞을 지우며 걸치면(트리거 글자 삭제) 닫는다. 확정 자신의 편집은 건너뛰고(`accepting`), 확정은 나가 있는 요청을 지운다(그 응답이 확정 뒤 목록을 다시 열었다) | 적대적 1·3·5회차 |
| **요청·응답** | 낡은 응답을 버리고 다시 물을 때는 **그 요청의 트리거**로 묻는다(`asked_trigger` — 대기 중에 친 글자가 있으면 그것). 사용자가 닫으면(Esc·수정자 chord·바깥 클릭 — `cancel`) 나가 있는 요청의 응답도 버린다. Enter 는 나가 있는 재요청을 버리고, 확정이 resolve 를 기다리는 동안에는 다시 묻지 않으며, 기다린 확정은 **Enter 때 고른 항목**을 넣는다(`pending_item` — 그 사이 다시 좁혀 선택이 preselect 로 돌아가도) | 적대적 8회차 — 셋 다 커서 하나에서도 있던 구멍이다 |
| **하지 않는 것** | `overwriteAfter`(caret 뒤를 덮는 textEdit 끝 — 우리 항목은 머리만 싣는다) · 커서마다 다른 들여쓰기 맞춤(스니펫이 없다) · 프레임이 상태를 다시 맞추며 닫는 경우(낱말 밖 caret)의 대기 지우기(다음 응답이 같은 판정으로 닫힌다) | 다음 |

**관측점**: `CPL11`(순수: 자리 — 같은 글이면 늘림·다르면 넣기만·primary 범위 안 caret 빠짐·겹치면 물러섬·같은 자리 둘·빈 접두사 · `mergeMany` 의 순서·복사·겹침) ·
`CPL12`(순수: 자리 끝 — 같은 시작의 import·맞닿은 넣기·빈 insert · `conflicts` 가 `mergeMany` 와 같다) ·
`CMP8`(제품 경계 — 커서 셋에서 `r` 을 치고 Enter: 같은 접두사 줄은 덮고 다른 글 뒤는 넣기만, caret 셋이 각자 끝, undo 하나로 세 자리와 커서 셋이 돌아온다) ·
`CMP9`(제품 경계 — primary 가 뒤쪽 커서: 앞 커서에서 쳐도 낱말 시작이 밀려 목록이 살고, 확정이 두 자리 모두 제 낱말을 덮는다) ·
`CMP10`(제품 경계, 가짜 서버 — 기다리는 동안 친 글자가 서버 자리를 낡았다고 표시하고 다시 물은 응답이 연다 · 열린 동안 친 글자가 textEdit 머리·import 를 밀어 `fake_import` 가 두 줄에 맞게, import 는 한 번 · 다시 묻는 요청이 나가 있는 채 확정해도 그 응답이 목록을 다시 열지 않음 · 트리거 글자를 지우면 닫힘) ·
`CMP11`(제품 경계, 가짜 서버 — 응답 전에 같은 줄 앞을 치지 않고 고치면 낡은 응답을 버리고 다시 물어, 확정이 제 낱말만 덮고 import 는 한 번) ·
`CMP12`(제품 경계, 가짜 서버 — 버린 응답은 `.` 트리거로 다시 물어 목록이 산다 · 나가 있는 재요청 중 Esc 면 그 응답이 와도 안 열린다 · 확정 대기 중 친 글자는 다시 묻지 않고 고른 `printf` 가 들어간다).

**적대적 검증(2026-10-10, 1~10회차 — 독립 리뷰어 여섯 + 뮤테이션 러너)**: 결함으로 고친 것 — 앞쪽 커서에서 치면 낱말 시작이 낡아 목록이 키마다
닫히고 확정이 앞 글을 덮음(편집 경로가 offset 을 민다) · 같은 시작의 import 를 caret 끝에서 빠뜨림(`siteEnds`) · start 만 보는 정렬이 맞닿은 넣기를
Overlap 으로 만들어 다른 커서가 전부 사라짐 · import 와 겹치면 커서를 전부 놓음 · 첫 응답을 기다리는 동안 엉뚱한 뷰로 재 안 밀림 · 트리거 글자를
지워도 목록이 남음 · 낡은 서버 자리(머리만 지우면 후위 완성이 깨짐 → 응답을 버리고 다시 묻는다) · 확정 뒤 나가 있던 응답이 목록을 다시 엶 ·
커서 수의 제곱 비용 · 버린 응답을 낡은 트리거로 다시 물어 `.` 목록이 닫힘 · Esc 뒤 재요청 응답이 목록을 다시 엶 · 확정 대기 중 재요청이 기다리던 Enter 를
지움 · 기다리는 동안 다시 좁혀 다른 항목이 확정됨. 등가로 남긴 뮤턴트 — `mergeCarets`(빈 insert 가 아니면 자리 끝이 겹칠 수 없다) · `accepting`(확정은 이미 복사한 변경·끝만 쓰고 곧 닫힌다 —
확정 편집이 낱말 시작 앞을 걸쳐 도중에 닫혀도 결과가 같다). 판정자 사각 — additional 밀기·Overlap 복구 갈래(가짜 서버의 import 는 offset 0 이라
못 밟는다 — 낱말 뒤 import 를 내는 서버로 재는 것은 다음) · 확정 자신의 대기 지우기(행 클릭 확정 경로 — 키보드는 Enter 가 먼저 지운다).

### 8.2h LSP 2단 ⑦ — code action (2026-09-19, 계획 공격 뒤의 결정)

edit이 포함된 복사 항목은 해당 결과 응답의 위치 인코딩을 보관한다. 준비된 서버를 다시
찾더라도 재시작 뒤 협상한 다른 인코딩으로 이전 edit을 해석하지 않는다. lazy resolve는
새 응답을 낸 서버의 현재 인코딩을 사용한다. [결과 인코딩 검증](plans/lsp-code-action-result-encoding.md)에
실제 PID 교체·협상과 멀티바이트 본문·Undo 대조를 기록한다.

lazy 항목의 서버 전용 data는 해당 응답 Client의 실행 식별자를 값으로 보유한다.
서버가 재시작했거나 같은 실행 파일의 Client가 교체되면 옛 항목은 resolve를 전송하지
않고 기존 없음 안내로 끝낸다. 사용자가 빠른 수정을 다시 요청하면 새 서버의 목록을
선택할 수 있다. ready edit은 원래 응답 인코딩으로 적용하는 기존 계약을 유지한다.
실행 식별자는 PID·시각·backoff 횟수와 독립적인 단조 증가 값이며 Client 제거 뒤에도
issuer를 유지한다. [설계·재현과 검증](plans/lsp-code-action-restart-data.md)을 따른다.

표시 중인 메뉴의 문서 버전 기록은 해당 메뉴의 항목과 함께 유지한다. 새 목록 요청은
별도 pending_snaps에 기록하고 실제 게시 때만 메뉴의 snaps로 옮긴다. 대기하거나
오버레이 뒤에서 버린 새 결과는 이전 메뉴의 변경 감지 검사를 갱신하지 않는다. 선택 뒤
resolve_snaps로 복사하는 경계는 유지한다. [메뉴 버전 검증](plans/lsp-code-action-menu-snapshot.md)에
실제 편집 뒤 오래된 적용 거절과 정상 새 메뉴/Undo 대조를 기록한다.

Save As가 새 저장 대상을 실제 adopt하면 이전 대상의 목록 대기·메뉴 항목·resolve를
각 원본별로 종료한다. 메뉴가 빌린 제목은 먼저 메뉴를 닫은 뒤 해제해, 이전 경로의
액션이 닫힌 파일 편집으로 재사용되지 않게 한다. 취소·쓰기 실패와 다른 문서의 새
요청은 보존한다. 실제 디스크와 혼합 원본 대조는 [대상 수명 계획](plans/lsp-code-action-save-as.md)을 따른다.

**계획 공격이 드러낸 것.** ① 결과는 `WorkspaceEdit` — §8.2f 의 `apply`(전부 검증·저장 정책·기록)를 **두 번째 소비자**가 그대로 쓴다(요청
시점 revision 스냅숏도 같다). 새로 서는 것은 「무엇을 묻고, 무엇을 목록에 내고, 고르면 어디로 가는가」뿐. ② **목록은 메뉴다** — 타이핑으로
좁히는 것이 아니라 고르는 명령 목록이므로 ui §8:441 「메뉴는 `context_menu.zig`」가 맞고(`suggest_box` 가 아니다), 우클릭·`⚙`·리소스 팝오버가
쓰는 그 하나에 갈래(`code_action_menu`)를 더한다 — 모달이라 열린 동안 키는 잡힌다(`Esc`·다른 키 = 닫힘, VS Code 의 action widget 과 같다).
③ **문맥 진단이 있어야 fix 가 온다**(clangd 실측 — 사용자 요청의 적대적 검증): 원본 진단 그대로 / `range`+`message`+`severity`+`code` 만 → 같은
`insert ';'` / 문맥을 비우면 **없음**. 우리 `Diagnostic` 은 넷을 다 든다. 서버가 진단에 실은 `data`(LSP 3.16 — JSON 원문)와 `source` 문자열도 들어
문맥에 그대로 되돌린다 — ruff 는 줄 단위 fix 를 `data` 에 싣고, 문맥 진단의 `source` 가 제 것(`Ruff`)일 때만 그 fix 를 낸다(§8.2u 실측; clangd 는 둘 다
필요로 하지 않았다). ④ rust-analyzer
는 `edit` 을 **지연**해 낸다(`codeAction/resolve` 가 있어야 edit 이 온다) — 첫 조각에 resolve 를 넣지 않으면 그 서버에서는 목록만 뜨고 아무것도
안 된다 → 넣는다. ⑤ `command` 만 있는 항목·`edit` 과 `command` 가 함께인 항목의 `command` — §8.2 seam 은 `workspace/executeCommand` 를 기본 거부로
못 박았다 → command 는 실행하지 않는다(전자는 숨기고, 후자는 edit 만).

**레퍼런스(동작만).** VS Code `editor.action.quickFix` = `⌘.`(mac), action widget: `↑↓`/`Enter`/`Esc`, `isPreferred` 가 앞, 진단이 있는 줄의 전구.

**서버가 여럿이면**(보조 언어 서버 §8.2u): 그 문서의 code action 을 하는 클라이언트마다(주 서버 먼저) **그 서버의 진단**을 문맥으로 따로 묻고, 모두
답하거나 **첫 답 뒤 0.5 초**(`code_action.aux_grace_ms`)가 지나면 받은 것을 **주 서버 먼저** 합쳐 한 메뉴로 낸다(늦은 서버 하나가 메뉴를 붙잡지 않는다;
첫 답 전에는 서버 하나일 때처럼 시한이 없다). 응답 Client가 요청 문서를 소유하는지 `findDoc`의 공유 문서 lease로 먼저 확인하고 (서버, seq) 로 가른다 — seq 는 클라이언트마다 따로 센다. 항목은 그 서버를 기억해 resolve 는 그
서버로 가고 적용은 그 서버의 위치 인코딩으로 한다. 받은 항목이 없으면 오류로 답한 서버의 이유, 그것도 없으면 「없음」.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **트리거** | `quick_fix` — `⌘.`(ETX4 ⑵ 예외 — 전역 표에 `.` chord 없음, `needs_editable = true`) · 팔레트 「Editor: Quick Fix…」. 서버가 없거나 `codeActionProvider` 가 없으면 무동작 | VS Code |
| **요청** | id `7e8+seq`, `textDocument/codeAction{range, context{diagnostics, triggerKind: 1}}`. `range` = 선택이 있으면 그것, 없으면 caret. `context.diagnostics` = 그 범위와 겹치는 `.lsp` 진단을 `range`·`message`·`severity`·`code` 로 되돌린다(byte → 서버 인코딩). 보내기 전 `flushDocument`, 요청 시점 열린 문서 revision 스냅숏(§8.2f). 한 번에 하나 — 새 요청이 앞 것을 대체 | 위 ③ |
| **목록** | `(Command \| CodeAction)[]` 중 **`edit` 이 있거나(`resolveProvider` 면) `data` 로 resolve 할 수 있는 `CodeAction`** 만. `disabled` 는 숨긴다. `isPreferred` 가 앞(안정 정렬). 상한 25(메뉴 버퍼). 0 이면 알림 「사용할 수 있는 코드 액션이 없습니다」 | 위 ⑤ · VS Code |
| **메뉴** | `context_menu` 를 caret 셀 아래에 연다(`at_anchor` — 앵커가 caret 아래 줄). 항목은 `title` 그대로(kind 는 첫 조각에서 표시하지 않는다). `↑↓`/`Enter`/클릭 확정, `Esc`·다른 키·바깥 클릭 닫힘 | ui §8 규칙 넷 · §8:441 |
| **확정** | `edit` 이 있으면 §8.2f `apply`(전부 검증 → 열린 Term undo 하나·디스크·저장 정책·기록 — `Undo Last Rename` 이 이것도 되돌린다). 없으면 `codeAction/resolve`(id `8e8+seq`, 고른 항목의 JSON 그대로) → 응답의 `edit` 을 같은 길로. 낡음·root 밖·거부 알림은 §8.2f 것 그대로. `command` 는 실행하지 않는다 | 위 ①④⑤ |
| **하지 않는 것** | 전구(gutter 표시) · `Fix All` 명령 · `command` 실행 · kind 별 묶음·머리글 · 메뉴의 `only` 필터 · refactor 미리보기 · 25 넘는 목록(저장 시 code action 은 §8.2s) | 다음 조각 |

**적대적 검증(2026-09-19, 1~4회차 · 변이 30)**: 1회차 순수 10 → 1(무효 2 → 유효로 재실행) · 2회차 상태 기계·요청 13 → 3 · 3회차 배선 7 → 1 ·
4회차 재실행 5 → 0. 판정자 보강 셋, 죽은 가드 1 제거, 등가 1:
- **A6** `Command` 형을 거르는 가드 — 뒤의 「`edit` 도 `data` 도 없음」이 이미 숨겨 **죽은 코드**였다 → 걷어내고 주석.
- **B5** 항목 상한 25(메뉴 버퍼) — 가짜 서버 `MANYACT`(data-only 30 개)로 잰다; 상한이 없으면 버퍼 밖을 써 **ABRT** 로 죽는다(방어이자 뜻).
- **B8** resolve 응답에 `edit` 이 없으면 알림 — 가짜 서버 `RESOLVEEMPTY` 로 잰다.
- **B13** resolve 요청의 capability 검사 = 등가 — `parse` 가 resolve 불가 서버의 data-only 항목을 이미 숨겨 그 길로 못 온다(방어로 남김).
- **C6** 알림 번역(ko)이 바뀜 — 판정자가 `t()` 로 같은 표를 읽어 동어반복이었다(§8.2e 와 같은 실수) → `tIn(.ko/.en)` 의 글자로 직접.

**관측점**: `LSJ11`(순수: codeAction 요청 id·range·context.diagnostics·resolve 요청·capability) · `CAX*`(순수: 항목 파싱 — `edit`/`data`/`command`/`disabled`/
`isPreferred` 정렬·Command 형 거름) · `CA1`(제품 경계: 가짜 서버 — `⌘.` 로 진단 자리의 fix 와 lazy 항목이 메뉴에, command-only 는 없음; fix 를 고르면 진단
범위가 바뀌고 undo 하나·기록; lazy 를 고르면 resolve → edit 적용; `Esc`·바깥 클릭 닫힘; 문맥 없는 자리(`NOACT`)는 알림; 낡은 revision 전체 거부; resolve
오류 알림; 낡은 seq) · `CA2`(capability 없음).

**지연 resolve의 신원.** 항목 선택 때의 surface·문서 객체·저장 대상 epoch와 revision 스냅샷을 별도로
보존한다. 다음 목록이 메뉴의 surface나 스냅샷을 바꿔도 선택한 작업에는 그 값을 쓰지 않는다.
동일 exe/seq만으로 정산하지 않고 선택 문서의 해당 Client에서 온 응답인지 확인한다. 무효 문서의
결과는 적용하지 않는다. [resolve 출처 계획](plans/code-action-resolve-origin.md)이 검증 범위를 기록한다.

### 8.2i LSP 2단 ⑧ — semantic tokens 2층 (2026-09-20, 계획 공격 뒤의 결정)

**계획 공격이 드러낸 것.** ① visual-mapping §5 가 층 구조를 이미 계약해 뒀다 — 구문 트리(즉시·항상) 위에 LSP semantic tokens(지연 도착·의미
인식)가 **부분적으로** 덮고, 어휘는 각자 우리 `Role`(11색)로 다대일 매핑하며, **보이는 범위만** 묻고 범위를 못 하는 서버는 전체로 물러난다.
그 절이 정한 것은 그것까지고, 요청 시점·낡은 토큰·매핑 표·상한은 여기서 정한다. ② **실측** — rust-analyzer 1.96.1: `range` 지원, legend 가 표준
23종 밖의 것을 잔뜩 낸다(`builtinType`·`angle`·`brace`·`escapeSequence`·`formatSpecifier` …, 수식자도 `library`·`associated` 등) → **legend 이름으로
매핑하고 모르는 것은 무색**(우리가 `tokenTypes` 를 선언해도 서버는 제 legend 를 낸다); 로드 전에는 `-32801 content modified` **오류**로 답한다(다시
묻는다); 12줄에 토큰 60(≈5/줄). clangd: **`range` 없음, `full{delta}` 만** → 전체로 물러난다; 76,760줄·2.5 MB `parser.c` 가 토큰 1,874·39 KB·6 ms(자료
표라 적다) → 전체 요청의 상한은 문서 크기가 아니라 **토큰 수**로 둔다. ③ 편집 중의 낡은 토큰 — VS Code 는 옛 토큰을 편집만큼 **밀어** 새 것이 올 때까지
보인다(키마다 색이 꺼졌다 켜지면 깜빡인다); 우리는 편집 통지가 한 자리(`syntax onEdit` 와 같은 함수)를 지나므로 같은 자리에서 민다. ④ 위치는 서버
인코딩의 (줄, 글자, 길이)라 `position.offsetOf` 로 byte 로 옮긴다(한 줄 토큰만 — `multilineTokenSupport: false`). ⑤ 렌더 합성은 이미 「마지막 스팬이
이긴다」(`syntax_colors.lineColors`) — 1층 스팬 뒤에 2층 스팬을 문서 순서로 섞어 넣으면 겹치는 자리만 2층이 이긴다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **capability** | `textDocument.semanticTokens{requests: {range: true, full: true}, tokenTypes: 표준 23, tokenModifiers: 표준 10, formats: ["relative"], multilineTokenSupport: false, overlappingTokenSupport: false}`. 서버의 `semanticTokensProvider{legend, range, full}` 를 읽는다 | LSP 3.17 |
| **요청** | id `10e8+seq`(§8.2a 표에 열 번째 칸). **capability 로 갈린다**(시도하고 물러나는 폴백이 아니다 — `initialize` 응답의 `range`/`full` 로 처음부터 정한다): `range` 를 냈으면 **보이는 원본 줄 범위 ± 20줄** 을 `semanticTokens/range`, 안 냈으면(clangd) `semanticTokens/full`(delta 는 안 쓴다). 보내기 전 `flushDocument`; 요청은 그 문서의 `document_state.State.notifications.lsp_version` 을 단다 | §5 「보이는 범위만」·② |
| **시점** | 프레임마다 판정: 서버 ready·provider 있음·요청 없음·(토큰의 version ≠ 문서 version **또는** 보이는 범위가 덮인 범위 밖) **그리고 마지막 편집 뒤 120 ms** 가 지났을 때. 한 번에 하나, 대기 중 바뀌면 `dirty` 로 응답 뒤 한 번 더 | 타이핑마다 왕복하지 않는다(VS Code 도 지연) |
| **응답** | 그 요청의 version 과 지금 version 이 다르면 **버린다**(다시 묻는다). `-32801`(content modified)·오류·`null` 도 버리고 다시. `data` 를 relative 로 풀어 byte 스팬으로 — legend 이름을 `Role` 로 옮기고 모르는 것·무색 것은 뺀다. **상한 50,000 토큰** — 넘으면 앞부분만 | ② |
| **매핑(코드가 소유 — `session/lsp/semantic.zig`)** | `type·class·struct·enum·interface·typeParameter·builtinType·enumMember` → `type_name` · `function·method·macro` → `function` · `keyword·modifier·builtinAttribute?` → `keyword` · `comment` → `comment` · `string·character·regexp·escapeSequence` → `string` · `number·boolean` → `number` · `property·event` → `property` · `decorator·attribute·derive` → `attribute` · `operator` → `punctuation` · `variable·parameter·namespace·label·lifetime·그 밖` → 무색(1층이 그대로). 수식자는 첫 조각에서 안 쓴다 | §5 「다대일·색이 상한」 — tree-sitter 표(`syntax_capture`)와 같은 방향 |
| **편집 중** | 편집 통지(`start, old_end, new_end`)로 토큰을 민다: 편집 구간과 겹치는 토큰은 버리고 뒤는 `new_end - old_end` 만큼 옮긴다. 범위를 모르는 편집(undo/redo)은 전부 버린다. 민 토큰은 문서 version 이 아직 안 맞으므로 다음 요청이 갈아 끼운다 | ③ |
| **렌더** | `editor_syntax.lineColorsInto` 가 1층 스팬 뒤에 2층 스팬을 **문서 순서로 병합**(같은 시작이면 2층이 뒤) → 「마지막이 이긴다」로 겹친 자리만 2층 | ⑤ |
| **닫힘·수명** | 문서와 함께(`releaseEditorTerm`). 서버가 죽거나 provider 가 없으면 토큰 없음 — 1층만(저하, 실패 아님) | §5 「LSP 부재는 정확도 저하」 |
| **하지 않는 것** | `full/delta` · 수식자 색(deprecated 취소선 등) · 미니맵의 2층(§6 — 전 문서) · 토큰 기반 접힘  | 다음 |

**서버 호환성과 복구.** `gopls` 내장 항목은 `initialize.initializationOptions.semanticTokens: true`를 보낸다. 기본 비활성화인 서버에 기능을 요청하면서 빈 응답만 캐시하지 않도록 한다([gopls 설정](https://go.dev/gopls/editor/vim#semantic-tokens)). 다른 서버에는 이 옵션을 보내지 않는다.
`workspace.semanticTokens.refreshSupport`를 선언하고 `workspace/semanticTokens/refresh`에는 `null`로 답해 해당 클라이언트 문서들을 dirty로 만든다. 이미 진행 중인 요청의 seq는 유지한다.
응답이 `editor/semantic.response_timeout_ms`까지 없으면 순수 요청 판정자 `lsp_requests.expire`가 대기를 풀고 일반 오류와 같은 quiet 간격 뒤 다시 묻게 한다. 이전 seq 응답은 새 요청을 풀지 못한다.
`window/showMessageRequest`에는 선택한 행동이 없다는 `null`을 반환한다([LSP showMessageRequest](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#window_showMessageRequest)). Metals의 빌드 가져오기를 자동 승인하지 않는다. `initialized` 뒤 `didChangeConfigurationFor`가 `settings.metals.enableSemanticHighlighting: true`를 보내 초기 설정 대기를 완료한다. 빌드 대상과 의존성 준비는 프로젝트 책임이다. 그 밖의 서버 요청 거부 정책은 유지한다.

**구현이 계약에 되먹인 것.** ① **가시 변화는 1층이 못 가르는 자리에서만 난다** — 캡처 실측: C 의 `#define N` 의 `N`(1층 constant → number 색 →
2층 macro → function 색)·구조체 필드 `x`(1층 field → 2층 property), Rust 표본(`use std::collections::HashMap` · `fn add(a: i32…)`)은 tree-sitter 쿼리가 이미
타입·함수·필드를 가려 **바뀐 자리가 0**이었다. 2층의 값은 TS/JS 처럼 1층이 class 와 variable 을 못 가르는 언어·매크로·typedef 이름의 사용처에 있다.
② range 요청은 `position.lineRange`가 반열림 끝을 만든다. 중간 줄은 다음 줄의 0열, EOF는 실제 마지막 줄의 길이(협상 인코딩 단위)다 · `last_edit_ms == 0` 은 「아직 편집이 없다」라 조용 시계를 안 본다 · 응답이 오류면 조용 시계를 되감아
곧바로 되묻지 않는다. ③ 색 배열은 렌더 축이라 창 앞 줄만큼 빈 슬롯이 앞에 선다(판정자가 `first_line` 을 뺀 첨자로 읽다 틀렸다). ④ **TS 실측(typescript-language-server 6.0 + typescript@5)**:
`range`·`full` 둘 다 내고 legend 에 표준 밖 `member`(메서드 — function 으로 매핑). 표본(class·enum·enumMember·console.log)에서도 **바뀐 자리 0** — 이유가 다르다: 2층이
`enumMember → property`·`member → function` 을 냈지만 우리 팔레트에서 **property 와 function 이 같은 색(bright blue)**이고 `variable` 은 무색이라 구분이 색에서 사라진다.
색 11개 상한(§5.3)의 대가였다 — **2026-09-21 자리를 갈랐다**(property = ANSI 7, attribute = ANSI 5; visual-mapping §5.3): 역할은 그대로 11개. ⑤ `npm i -g … typescript` 는 이제 typescript@7(네이티브, `tsserver.js` 없음)을
받아 typescript-language-server 6.0 이 `initialize` 에서 죽는다 → TS 는 서버 **후보 셋**(§8.2a 「서버 찾기」: `tsgo --lsp --stdio` → `typescript-language-server --stdio` →
`tsc --lsp --stdio`)으로 갈고, 설치 명령은 `@typescript/native-preview` 를 앞세운다. 실측: `tsgo --lsp --stdio` 와 typescript@7 의 `tsc --lsp --stdio` 는 같은 서버로
표준 legend 22 종류(`member` 없음)·`range`·`full` 을 낸다.

**관측점**: `LSJ15`(순수: capability·provider 파싱·요청 둘·id 칸) · `SEM1`(순수: relative 풀기·legend 매핑·모르는 종류 무색·상한·인코딩 utf-16·legend 없는
provider) · `SEM2`(순수: 편집 밀기 — 앞·겹침·뒤) · `ES40`(순수: 1층+2층 병합 — 겹친 자리만 2층, 꼬리 1층 유지) · `SMT1`(제품 경계: 가짜 서버 — range 요청·
응답 뒤 색·편집 밀기·120 ms·낡은 version 버림·undo 는 밀기·스크롤 범위·반열림 끝) · `SMT2`(`full` 폴백·provider 없음·오류 응답 뒤 되묻기).

**적대적 검증(2026-09-20, 1~5회차 · 변이 50)**: 1회차 순수 20 → 4 · 2회차 제품 20 → 4 · 3회차 배선 10 → 4 · 4회차 재실행 5 → 2 · 5회차 재실행 1 → 0. 첫 실행은
`.zig-cache/o` 만 지운 탓에 빌드 러너가 없어 **50 전부 「죽음」으로 찍힌 헛것**이었다(검증 도구부터 검증) — 캐시를 통째로 지우고 다시 돌렸다. 판정자 보강 다섯,
죽은 가드·등가 일곱:
- **A3** legend 없는 provider 는 미지원 · **A8** 모르는 종류 첨자는 무색(처음 판정자는 그 튜플을 줄 밖에 둬 그 이유로 빠졌다 — 픽스처가 개념을 갈라야 한다).
- **B19** 마지막 2층 스팬 뒤의 1층 꼬리가 남는다(`ES40` 의 `void`) · **C6** range 끝은 반열림(`hi+1`) — 1층도 선언을 함수로 칠해 색으론 못 가르고, 끝 줄바꿈 없는
  문서의 마지막 줄 토큰이 **스팬 목록**에 드는지로 잰다(두 번 헛돌았다: 끝 빈 줄이 있으면 `hi` 가 그 줄이라 등가, 색은 1층이 이미 같았다).
- 등가·죽은 것: **A9**(`len == 0`)·**A10**(`end > content.len`) 은 `end <= start` 와 `offsetOf` 의 줄 끝 묶기가 이미 거른다 → 뺐다 · **B2**(tick 의 provider 검사 —
  요청이 다시 본다) → 뺐다 · **B15**(onEdit 의 `dirty` — 편집이 version 을 올린다) → 뺐다 · **B20**(1층이 비면 2층도 안 그림 — 글자가 있어야 토큰이 있다) ·
  **C2**(`is_error` — 오류 응답엔 result 가 없다) · **C5**(seq 증가 — 한 번에 하나) · **C8**(undo 를 빈 범위로 — undo 도 `spanFromInverse` 가 범위를 내어 `null` 경로는
  방어) 은 방어로 남기고 주석.

### 8.2j LSP 2단 ⑨ — `foldingRange` 접힘 3층 (2026-09-21, 계획 공격 뒤의 결정)

**계획 공격이 드러낸 것.** ① visual-mapping §4 가 접힘 소스를 **세 층**(들여쓰기 → tree-sitter 쿼리 → LSP `foldingRange` — *"서버가 주면 가장 위다"*)으로
이미 계약했고, §4.1f 가 「못 센 것 ≠ 접을 것 없음」·래치 규율을, 커서 규칙(접힌 안의 커서는 머리로)을 §4 가 정해 뒀다. 이 절은 **요청 시점·응답
검증·두 번째 층과의 순서·편집 뒤**만 정한다. ② **실측(2026-09-21, `lineFoldingOnly: true` 로 물었다)** — rust-analyzer: `endLine` 이 **닫는 괄호 줄**
(tree-sitter 층과 같은 모양), `imports`·`comment` 종류를 내고, **같은 시작줄의 중복**(`let p = Point {` 19..22 와 19..21, `if` 23..25 두 번)을 낸다 · tsgo:
`endLine` 이 **닫는 괄호 앞 줄**(VS Code 모양 — 접어도 `}` 가 보인다), `startCharacter`/`endCharacter` 를 같이 낸다 · clangd: 전부 `region` 종류,
닫는 괄호 앞 줄. 셋 다 `foldingRangeProvider: true`, 지연 0~28 ms. ②′ rust-analyzer 는 didOpen 직후엔 답하지만 **로드가 시작된 뒤 끝날 때까지 `null`(프로브 0.3 s) 또는 `[]`(앱 첫 실측 — 화살표가 안 섰다)** 을 낸다 — 오류가 아니라 정상 응답 모양이라 「빈 것 = 접을 것 없음」으로 적으면 안 된다. **서버마다 `}` 가 보이거나 숨는다** — 명세가 *"folded area ends with the line's last
character"* 라 `endLine` 은 서버의 것이고 우리는 그대로 따른다(정규화하면 서버가 낸 `imports`·`comment` 범위처럼 괄호가 없는 것에서 틀린다). ③ **편집은
오늘 이미 접힘을 통째로 놓는다**(`refreshAfterEdit` → `dropFoldState` → 들여쓰기로 다시 세움 → 파싱이 끝난 프레임에 구문 승격) — 그래서 3층의 갱신도
「편집 뒤 조용해지면 다시 묻고, 응답이 갈아 끼운다」로 같은 사다리에 얹힌다. **순서가 문제다**: 큰 문서는 파싱이 여러 프레임이라(§2.1a) LSP 응답이
승격보다 **먼저** 올 수 있고, 그때 승격이 3층을 덮어쓰면 안 된다. ④ 갈아 끼우면 접어 둔 것이 풀린다 — 승격과 같은 규율(*"틀린 곳이 접힌 채로 남는 것보다
펼쳐지는 편이 낫다"*)이고, 편집이 이미 전부 풀어 두므로 실제로 잃는 것은 「응답 전 100 ms 안에 접은 것」뿐이다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **capability** | `textDocument.foldingRange{lineFoldingOnly: true, foldingRangeKind: {valueSet: [comment, imports, region]}}`. 서버의 `foldingRangeProvider`(bool 또는 객체)를 읽는다 — 없으면 3층 없음(1·2층 그대로) | LSP 3.17 · §4 「없어도 접기가 사라지지 않는다」 |
| **요청** | `textDocument/foldingRange`, id `11e8+seq`(§8.2a 표에 열한 번째 칸). 문서 전체(범위 인자가 없다). 보내기 전 `flushDocument`; 요청은 그 문서의 `document_state.State.notifications.lsp_version` 을 단다 | ② 지연 0~28 ms — 전체라도 싸다 |
| **시점** | 프레임마다(`advanceSyntax` — 승격과 같은 자리, 프레임이 줄 표를 잡기 전) 판정: 서버 ready·provider·요청 없음·(든 범위의 version ≠ 문서 version 또는 `dirty`) **그리고 마지막 편집 뒤 120 ms**. 한 번에 하나 | §8.2i 와 같은 시계 |
| **응답 검증(코드가 소유 — 둘로 나뉜다: version 대조·「아직 아니다」·조용 시계 배수는 `platform/macos/app_session/editor/fold_lsp.zig` 의 `onResponse`·`retryLater`, 항목 걸러내기·정렬·레벨은 `session/lsp/fold_range.zig` 의 순수 `decode`. 2026-10-11 정정 — 처음엔 `fold_range.zig` 하나로 적었다. 두 파일은 같은 커밋 `72843ae94` 에서 났고 앞의 셋이 `fold_range.zig` 에 있던 적은 없다)** | 그 요청의 version ≠ 지금 version 이면 **버리고 다시**(`dirty`). 오류·`null`·**빈 배열**은 「아직 아니다」 — 아래 층을 그대로 두고 조용 시계를 두 배씩 늘려(120 ms → … → 7,680 ms 상한) 되묻는다(실측 ②′: rust-analyzer 가 로드 중 `null`/`[]` 을 낸다 — 빈 것을 「접을 것 없음」으로 적으면 그 문서의 3층이 편집 전까지 안 선다). 접을 것이 정말 없는 문서는 상한 주기로 작은 요청 하나가 계속 나간다(받아들인 비용). 항목은 `startLine < endLine`(머리 한 줄짜리는 안 만든다 — §4.1f)·`endLine < 줄 수` 만 받고, `(startLine ↑, endLine ↓)` 로 정렬해 **같은 시작줄은 큰 것 하나**(tree-sitter 층의 `best` 와 같은 규칙), **엇갈리는 것**(열린 범위 안에서 시작해 그 밖에서 끝남)은 버린다 — 접힘 모델이 중첩만 안다. 레벨은 열린 범위 스택 깊이(승격과 같은 정의). `startCharacter`·`endCharacter`·`collapsedText` 는 안 읽는다(줄 접힘 — §4.1f) | ② rust-analyzer 의 중복 |
| **층 순서** | `editor_fold_source ∈ {indent, syntax, lsp}`. `dropFoldState` 가 `indent` 로 되돌리고, 승격은 `lsp` 면 **건너뛴다**(3층이 이미 덮었다), 3층 적용은 언제나 덮는다(`syntax` 위든 `indent` 위든). 적용은 승격과 **같은 마무리**(`keepFoldView` → 갈아 끼움 → `rebuildVisible` → `finishFoldChange` — 접어 둔 것은 푼다) | ③④ |
| **편집 중** | 편집이 `dropFoldState` 로 전부 놓고 들여쓰기로 세운다(오늘 그대로) → 승격 → 조용 120 ms 뒤 3층이 다시 묻는다. 편집 통지는 조용 시계만 되감는다(범위는 안 민다 — 편집이 이미 놓았다) | ③ |
| **종류** | `kind`(`comment`·`imports`·`region`)는 받되 **쓰지 않는다** — 종류별 접기 명령(「주석 전부 접기」)이 없다 | 다음 |
| **닫힘·수명** | 문서와 함께. 서버가 죽거나 provider 가 없으면 2층까지(저하, 실패 아님) | §4 |
| **하지 않는 것** | 종류별 접기 · `collapsedText` 표시 · 문자 단위 접힘 · 응답 전에 접은 것 보존(④) · 비교 뷰(접힘 자체가 없다) | 다음 |

**구현이 계약에 되먹인 것.** ① **표식 배열의 구멍** — `ensureFoldRanges` 는 들여쓰기 범위가 0이면 gutter 표식 배열을 잡지 않았고, 그 위에 2·3층이 범위를
올려도 **화살표가 안 섰다**(`use` 두 줄에 한 줄짜리 fn 만 있는 파일: 들여쓰기 0 · 서버 `imports` 1). 갈아 끼우기를 한 자리(`installFoldRanges`)로 모으면서 표식
배열도 거기서 맞춘다 — 승격(2층)도 같은 구멍을 갖고 있었다. ② 빈 응답의 뜻(위 ②′). ③ 캡처 실측(rust-analyzer): 3층은 tree-sitter 가 못 내는 **`use` 묶음·
`///` 문서 주석 묶음**을 접는다 — 2층과의 가시 차이는 거기서 난다(블록 자체는 둘 다 접는다; `}` 가 숨는 것은 rust-analyzer 도 같다).

**관측점**: `LSJ16`(순수: capability·provider 파싱(bool·객체)·요청·id 칸 11e8·classify·칸 밖) · `FRG1`(순수: 정렬·중복·엇갈림·한 줄·줄 수 밖·레벨·종류 무시) ·
`FRG2`(provider bool·객체·거짓·없음) · `FRG3`(깊이 상한) · `FLD1`(제품 경계: 가짜 서버 — 들여쓰기 0 문서에서 표식 배열이 잡힘·열면 묻고 응답이 구문 층 위에
범위를 갈아 끼움·승격이 3층을 안 덮음·전체 접기가 서버 범위로·편집 뒤 120 ms 재요청·낡은 응답 버림) · `FLD2`(빈 응답은 되묻기·provider 없음·오류 응답 뒤
두 배 조용 시계) · `FLD3`(갈아 끼우기 전의 어느 할당 실패도 적용이 아니고 새지 않는다) · `FRG4`(상한). 캡처 훅 `MARU_FORCE_FOLD_ALL=<indent|syntax|lsp>`(그 층이
선 뒤 전체 접기 한 번).

**적대적 검증(2026-09-21, 1~4회차 · 변이 37)**: 1회차 순수 15 → 2 · 2회차 제품 14 → 1 · 3회차 배선 9 → 1 · 4회차 재실행 3 → 0. 판정자 보강 셋, 등가 하나:
- **A6** 열린 범위의 pop 조건 `<` → `<=`: 앞 범위의 **마지막 숨은 줄에서 시작해 밖으로 나가는** 범위가 엇갈림으로 안 걸렸다 → `FRG1` 에 26..30(16..26 뒤) 추가.
- **A11** 상한 `max_ranges` 를 안 봄 — 상한을 넘는 응답이 판정자에 없었다 → `FRG4`(50,010 항목 → 50,000).
- **B14** 갈아 끼우기 실패에도 `applied`·`source = lsp` — OOM 이 판정자에 없었다 → `FLD3`(FailingAllocator 로 모든 할당 자리; 갈아 끼운 뒤의 실패는 적용이다 —
  `PROMO1` 과 같은 축). 변이는 `ranges` 누수로도 죽는다.
- **C8**(release 가 3층 상태를 안 놓음) — 두 호출자 모두 곧 Term 을 부수므로 관측 불가 → 등가, 규율로 남기고 주석.
- **CI 되먹임**: `FLD2` 의 「240 ms 안에는 안 묻는다」가 CI 러너(느림)에서 창을 넘겨 빨갰다 — 제품이 (맞게) 물은 것. 「안 묻는다」 판정은 **실제 경과가 창
  안일 때만** 재고, 창은 글자 숫자·사건 시각은 판정자가 직접 잰다(제품 상수를 쓰면 상수를 바꾼 변이가 창까지 바꿔 산다). 5회차: 시계 변이 B3(의미 변이로
  다시)·B7·B8·B11·B13 → 0 생존.

### 8.2k LSP 2단 ⑩ — 저장 통지 `didSave` (2026-09-21, 계획 공격 뒤의 결정)

**계획 공격이 드러낸 것.** ① §8.2a 가 *"저장은 아직 서버가 알 필요 없다(진단은 didChange 로 온다)"* 고 적었는데 **실측에 뒤집혔다**(rust-analyzer 1.96,
JSON-RPC 프로브): 열면 `cargo check`(rustc) 진단이 오고, 오류를 **고쳐 `didChange` 를 보내도 15 s 동안 rustc 진단이 그대로** 남으며, 디스크에 쓰고
**`didSave` 를 보내야** `n=0` 으로 지워진다 — rust-analyzer 는 flycheck 를 저장에만 건다(gopls 도 같은 축). 즉 Maru 에서는 Rust 오류를 고치고 저장해도
빨간 진단이 **다시 열 때까지** 남아 있었다. ② 서버 셋이 다 받는다 — `textDocumentSync.save`: tsgo `true` · clangd `true` · rust-analyzer `{}`(객체, `includeText`
없음). 명세는 `textDocumentSync` 가 **숫자**(옛 `TextDocumentSyncKind`)일 수도 있다고 한다 — 그때는 `save` 선언이 없으므로 안 보낸다(capability 분기). ③ 저장은
사실이지 요청이 아니다 — 서버가 아직 없으면 **줄을 서지 않는다**: 뜨면 `didOpen` 이 지금 내용(= 디스크)을 통째로 보내고, rust-analyzer 는 열 때도 flycheck 를
돈다. ④ 통지 앞에 밀린 `didChange` 를 먼저 보낸다(`flushDocument` — 요청들과 같은 규율) — 서버가 「저장된 것」과 다른 본문을 든 채 저장 통지를 받으면 안 된다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **capability** | `textDocument.synchronization.didSave: true`. 서버의 `textDocumentSync` 를 읽는다: 객체면 `save`(`true` 또는 `{includeText}`), 숫자·없음·`save: false` 면 미지원 | LSP 3.17 · ② |
| **통지** | `saveDocument` 가 디스크 쓰기에 **성공한 뒤** `textDocument/didSave{textDocument{uri}, text?}` 한 통 — `includeText` 를 냈으면 저장한 본문을 싣는다. 보내기 전 `flushDocument`. 서버가 없거나 ready 가 아니거나 문서를 안 열었거나(크기 상한) 미지원이면 **아무것도 안 한다**(줄 서지 않는다) | ③④ |
| **하지 않는 것** | `willSave`·`willSaveWaitUntil` · (저장 시 포맷·code action 은 §8.2r·§8.2s) · §8.2f 가 **열려 있지 않은** 파일을 디스크에 쓰는 것에 대한 통지(그 파일은 서버에 안 열려 있다 — `didChangeWatchedFiles` 는 별개) · 이름 없는 문서 | 다음 |

**관측점**: `LSJ17`(순수: capability 선언·`didSave` 통지 둘(text 유무)·`saveCapsFromResult` — 객체 `true`/`{includeText}`/`false`·숫자·없음) · `SAV1`(제품 경계: 가짜 서버 —
저장이 `didSave` 를 보내고 그 앞에 밀린 didChange 가 먼저 가며(가짜가 본문 불일치를 진단으로 낸다) `includeText` 본문이 실리고, 저장 뒤 진단이 갈아 끼워진다) ·
`SAV2`(`save` 미지원·서버 없음 → 안 보냄·줄 서지 않음·**있다가 꺼진 뒤**에도 안 보냄). 캡처 훅 `MARU_FORCE_REPLACE_SAVE=<찾을 것>\t<바꿀 것>`(진단이 온 뒤 한 번 바꾸고 저장).

**구현이 계약에 되먹인 것.** 캡처 실측(rust-analyzer, 타입 오류를 고치고 저장): main 은 저장 뒤에도 gutter ✖·밑줄이 그대로였고, 이 조각 뒤에는 몇 초 안에 지워진다.

**적대적 검증(2026-09-21, 1~3회차 · 변이 14)**: 1회차 순수 7 → 0 · 2회차 제품 7 → 2 · 3회차 재실행 2 → 0. 판정자 보강 하나, 등가 하나:
- **B7** ready 검사(`readyClientFor`)를 우회 — 서버가 **있다가** `lsp.enabled = false` 가 된 뒤의 저장에서 didChange·didSave 가 나갔다 → `SAV2` ⑶.
- **B6** 통지에 「지금 내용」을 싣기 — 디스크 쓰기가 동기라 `saved_content` 와 같은 값(재편집이 끼어들 수 없다) → 등가, 뜻으로 두고 주석.
- **B3**(includeText 무시)은 처음 「미사용 인자」 컴파일 오류로 죽어 의미 변이로 다시 돌렸다 — `SAV1` 의 `fake: saved 16` 이 잡는다.

### 8.2l LSP 2단 ⑪ — 참조 피커 (2026-09-21, 계획 공격 뒤의 결정)

표시된 행의 경로·위치와 응답 서버의 위치 인코딩은 같은 결과 snapshot에 속한다.
새 요청이나 오버레이 때문에 버려진 결과는 기존 행의 인코딩을 바꾸지 않는다. 새 행을
실제로 게시할 때만 인코딩도 교체한다. Save As 뒤 복사된 이전 경로로 탐색하는 기존 정책과
실제 서버 협상·파일 보존 검증은 [결과 목록 계약](plans/lsp-location-picker-save-as.md)을 따른다.

검색 종류도 같은 결과 metadata다. 기존 행을 열지 못했을 때의 안내는 표시된 결과의
종류를 따르며, 뒤에 시작한 다른 검색의 종류로 바뀌지 않는다. 새 결과가 실제 게시될 때만
교체한다. 실제 파일 삭제·단일 결과·새 대기 보존은 [종류 검증](plans/lsp-location-result-kind.md)을 따른다.

결과·알림·재시도 예약을 만들기 전에 요청 종류·seq·Client와 원본 surface·문서·저장 대상 epoch를
확인한다. 피커는 활성 문서의 본문을 읽으므로 그 활성 원본이 달라지면 응답을 취소한다. 예약된
재시도도 같은 활성 원본에서만 최신 caret으로 보내고, 문서 전환·닫기·Save As 뒤에는 취소한다.
다른 문서로 예전 명령을 옮겨 보내지 않는다. §8.2m의 세 명령도 이 경계를 같이 사용한다.
새 요청의 검색 종류·seq·owner는 실제 전송 성공 뒤 함께 게시한다. JSON 할당이나 전송에
실패한 새 명령은 기존 대기의 종류를 바꾸지 않는다. 명령을 다시 부를 때 예약·재시도 횟수를
초기화하는 기존 정책은 유지한다. [요청 게시 검증](plans/lsp-location-request-publication.md)에
실패 재현과 다음 정상 요청·파일/Undo 보존을 기록한다.
실행 증거와 미검증 범위는 [응답 소유 계획](plans/lsp-signature-reference-origins.md)을 따른다.
예약 시각·중복 tick·8회 상한·새 명령 교체·실제 문서 전환은
[재시도 수명 검증](plans/lsp-location-retry-lifecycle.md)에서 네 종류를 함께 대조한다.
실제 서버 종료·새 PID의 재검색·다른 root 종료·LSP 끄기/켜기는
[프로세스 재시작 검증](plans/lsp-location-server-restart.md)에서 구분한다. 대기 상태가
새 명령을 막지 않는 기존 정책과 게시 결과의 독립 수명은 유지한다.

참조·구현·타입 정의·선언 결과 검색은 공용 native IME 범위 문맥을 사용한다.
확정 query로만 기존 제목/보조 텍스트 필터를 적용하고 preedit는 표시만 한다. 후보 Return은
이동하지 않으며 별도 Return만 기존 accept/navigateTo로 간다. 필터 용량 확보에 실패하면
query/preedit·기존 shown·선택 행을 보존한다. 새 결과의 세대와 문서/명령 owner 경계,
실제 입력과 PNG/OCR의 증거 범위는 [참조 피커 IME 계획](plans/reference-picker-ime.md)을 따른다.

**계획 공격이 드러낸 것.** ① §8.2c 가 「여러 결과의 목록」을 하지 않는 것으로 두고 정의로 이동은 **첫 항목**만 썼다 — 참조는 본질이
「여럿」이라 목록 표면 없이는 못 선다. ② 그 표면은 새로 만들지 않는다: [native-editor-ui §7.5](native-editor-ui.md) 「피커는 팔레트를 다시 쓴다 —
새 오버레이 UI 는 없다」가 심볼 피커에서 이미 정한 규칙이고, 그 절이 **데이터 출처는 가르고 목록 역학은 합친다**(모듈 분리·오버레이 State 각자·
윈도잉은 매개변수화)고 적어 둔 대로 **세 번째 소비자**로 얹는다. 오버레이 등록은 한 자리(`InputFocus` 값 + `modalInputRole` 한 줄)라 비용이 작다.
③ **실측(2026-09-21, JSON-RPC 프로브)** — rust-analyzer: `Location[]`, **정렬되지 않았다**(선언이 마지막), 다른 파일(`src/util.rs`)이 섞여 온다,
`includeDeclaration: false` 면 선언이 빠진다, 지연 120~190 ms · tsgo: 정렬됨, **한 줄에 둘**(`make(p: Point): Point`), 31 ms · clangd: 0 ms. 셋 다
`referencesProvider: true`. → 순서는 우리가 정한다(현재 파일 먼저 → 경로 → 줄 → 열), 같은 위치 중복은 하나로. ④ 미리보기 줄을 보이려면 **다른
파일을 읽어야** 한다 — §5.2 「표시와 접근을 가른다」·§8.2 「URI 를 받았다는 이유로 grant 가 확대되지 않는다」: root 안 파일만 읽고(파일 64개·각
4 MB 상한, 넘으면 미리보기 없이 경로만), root 밖은 **행으로 보이되** 고르면 알림(정의로 이동과 같은 규율). ⑤ 결과가 하나면 목록을 띄우지 않고 바로
간다(VS Code `editor.gotoLocation.multipleReferences = peek` 의 「여럿일 때만」과 같은 결).

**레퍼런스(동작만).** VS Code macOS: `⇧F12` = `editor.action.goToReferences`(여럿이면 peek 목록, 하나면 이동), `⌥⇧F12` = 참조 뷰(패널). 없으면
「No references found」.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **트리거** | `goto_references` — `⇧F12`(편집기 컨텍스트 표 ⑶ 기능키, `needs_editable = false`) · 팔레트 「Editor: Go to References」. caret 자리 offset 으로 `textDocument/references{context.includeDeclaration: true}` | VS Code 키. 선언을 포함해야 「정의 자리」도 목록에서 보인다 |
| **요청** | id `12e8+seq`(§8.2a 표에 열두 번째 칸). 응답은 **지금 기다리는 seq** 일 때만 연다 — 낡은 것은 버린다. 서버가 없거나 ready 아니면 무동작. 보내기 전 `flushDocument` | §8.2c 와 같은 규율 |
| **결과(코드가 소유 — `platform/macos/reference_picker.zig`)** | `Location[]`(`LocationLink[]` 도 받는다 — `targetSelectionRange` 우선). `file:` 아닌 URI 는 뺀다. 같은 `(경로, 줄, 열)` 은 하나. **순서**: 현재 파일 → 경로 사전순 → 줄 → 열. **상한 500**(넘으면 앞부분만, 프롬프트에 「+」). 0 → 알림 「참조를 찾지 못했습니다」 · 1 → 목록 없이 이동 · 2+ → 피커 | ③⑤ |
| **행** | 제목 = 그 줄의 본문(앞 공백을 떼고, 라벨 폭에 맞춰 뒤를 `…`) · 우측 보조 텍스트 = `상대경로:줄`(현재 파일은 `:줄` 만). 미리보기 본문: 현재 문서는 메모리에서, root 안 다른 파일은 디스크에서(파일 64개·4 MB 상한 — 넘으면 제목이 경로), **root 밖은 제목이 「루트 밖」** 이고 본문을 읽지 않는다 | ④ · §7.5 「라벨은 host 가 잘라서 넘긴다」 |
| **필터** | 심볼 피커와 같은 것 — 제목·보조 텍스트에 **바이트 부분일치 + ASCII 접기**. 쿼리가 바뀌면 선택은 맨 위 | §7.5 「필터의 근거」 |
| **이동** | 고르면 **닫고 나서** §5.2 의 `navigateTo(path, pos{line, character, enc})` 하나로 — 정의로 이동과 같은 길(연 뒤 그 문서로 offset 을 푼다, 되돌아가기 스택이 따라온다). root 밖 행은 알림 「루트 밖이라 열지 않습니다」 | §7.5 「고르면 어디로 가나」 · §8.2c |
| **포인터** | 신뢰·복구 피커와 같다(`references_client.click` · `palette.panelHit`) — 결과 행 클릭은 그 행으로 이동(`Enter` 와 같은 `accept`), 패딩 띠·프롬프트 줄은 소비, **보이는** 패널 밖은 닫기. 모달 집합(`anyModalOpen`) 밖이라 `mouse()` 분기가 없던 때는 패널 위 클릭이 뒤로 내려갔다(2026-10-15). 행을 눌러 이동한 **겹클릭의 둘째·셋째 누름**도 그 클릭의 것이다(`swallow_multi_click` — 안 삼키면 이동한 문서의, 피커가 있던 자리 낱말이 골라졌다; 신뢰·복구 피커도 같다) | §7.5 |
| **닫힘** | `Esc` · 다른 오버레이 · 편집기 아님 · 보이는 패널 밖 클릭. 목록은 요청 때의 문서 기준이라 **편집하면 낡을 수 있다** — 열려 있는 동안은 오버레이가 키를 가로채 편집이 없다 | §7.5 |
| **하지 않는 것** | 편집기 안 인라인 peek 창 · 참조 뷰 패널(`⌥⇧F12`) · ~~declaration/typeDefinition/implementation~~(§8.2m) · 미리보기 캐시의 지속(피커 수명) · 다른 파일의 낡은 위치 보정 | 다음 |

**관측점**: `LSJ18`(순수: capability·요청·id 칸 12e8·classify·`locationsFromResult` 세 모양) · `RFP1~`(순수: 정렬·중복·상한·root 밖·미리보기 자르기·필터) ·
`REF1`(제품 경계: 가짜 서버 — `⇧F12` 로 피커가 열리고 행이 현재 파일 먼저·다른 파일·root 밖 순으로 서며 프레임에 실린다, `Enter` 가 닫고 이동(같은 파일 caret ·
다른 파일 새 Term · root 밖 알림), 필터가 선택을 맨 위로, 하나면 바로 이동, 없으면 알림, 낡은 응답 버림(결과 모양으로 잰다), 알림이 뜨면 피커가 닫히고 행이 놓임,
`content modified` 뒤 400 ms 되묻기(제품 tick 으로)·새 요청이 예약을 지움·상한 8) · `RFP4`(폭 나눔) · `FKB5`·`ETX4`(`⇧F12` 는 ⑶ 의 일곱 번째). 캡처 훅
`MARU_FORCE_REFERENCES=1`(서버 진단이 한 번 온 뒤).

**구현이 계약에 되먹인 것.** ① **로드 중 `content modified`** — 첫 캡처가 「참조를 찾지 못했습니다」였다: rust-analyzer 는 작업 공간을 읽는 동안 `-32801` 로 답한다.
오류 코드를 응답에 실어(`error_code`) `-32801`·`-32802` 는 알리지 않고 400 ms 뒤 caret 자리로 되묻는다(최대 8회, 새 요청은 예약을 지운다). ② **제목과 보조
텍스트가 겹쳤다**(캡처 실측 — `pub fn twice(p: &Point) -.zig-cache/…/util.rs:7`): 팔레트는 둘의 충돌을 안 보므로(§7.5) `build` 가 보조 텍스트를 먼저 28칸 꼬리
(`…/util.rs:3`)로 맞추고 **가장 긴 보조 텍스트**만큼 모든 행의 제목 폭을 줄인다(최소 12). ③ 상대 경로의 기준은 `withinNavRoot` 와 같은 root(`git_repo` →
파일 트리 root → 없음)다 — LSP 의 신뢰 root 와 다를 수 있다(캡처의 `.zig-cache/refrs/…` 가 그것).

**적대적 검증(2026-09-21, 1~6회차 · 변이 43)**: 1회차 순수 17 → 0 · 2회차 제품 14 → 3 · 3회차 배선 8 → 2 · 4회차 재실행 8(컴파일 오류로 죽은 넷은 의미 변이로) → 2 ·
5회차 2 → 0 · 6회차 폭 나눔 4 → 0. 판정자 보강 다섯, 등가 하나:
- **B1** 낡은 seq 응답 받기(`seq == 0` 변이) — 두 요청이 **같은 모양**의 답을 내면 「첫 것을 받고 둘째를 버린」 변이도 `dropped_stale == 1` → 첫 요청은 `zz`(다섯·피커),
  둘째는 `zzz`(하나·바로 이동)로 **결과 모양이 갈리게**.
- **B6** 필터 뒤 선택을 안 되돌림 — 선택이 0 인 채 필터해 안 보였다 → `↓↓` 뒤 필터 → `selected == 0`.
- **B9** 되묻기 간격 0 — 오류 직후 제품 tick 한 번에 요청이 안 나감(실제 경과가 300 ms 안일 때만 잰다 — `FLD` 판정자와 같은 축).
- **B14** 새 요청이 되묻기 예약을 안 지움 — 예약이 선 채 `⇧F12` → 응답 뒤 600 ms 동안 요청 수가 그대로.
- **C3** 알림이 피커를 안 닫음 — 피커가 열린 채 `showNotice` → 닫힘·행 놓임·`inputFocus == .notice`. (처음 세운 「팔레트 토글」은 제품 경로가 아니었다 — 토글은
  `dismissMessageOverlays` 를 안 부른다.) **C8** 되묻기 tick 을 세션 tick 이 안 부름 — 판정자가 직접 부르던 것을 `session.tick()` 으로.
- **B4**(root 밖 행도 연다) — `navigateTo` 의 `withinNavRoot` 가 같은 답을 내어 알림이 같다 → 등가, 방어로 두고 주석.
- **check 되먹임**: `REF1` 의 대기가 계수 합을 손으로 센 절대 수였다 — 합이 이미 그 수를 넘으면 곧바로 돌아와 4-샤드(느린) 실행에서 응답 전에 단언이 돌았다
  → 「보낸 요청이 전부 답을 받았다」(`received_references >= sent_references`)로 기다린다.

### 8.2m LSP 2단 ⑫ — 구현·타입 정의·선언으로 (2026-09-22, 계획 공격 뒤의 결정)

**계획 공격이 드러낸 것.** ① §8.2l 의 피커가 「위치 목록 → 0 은 알림 · 1 은 이동 · 2+ 는 피커」를 이미 세웠으므로 세 명령은 **method 만 다르다** —
표면·이동·되묻기·root 밖 규율을 그대로 쓰고 새 판정 축을 만들지 않는다. ② **실측(2026-09-22, JSON-RPC 프로브)**: rust-analyzer 는 셋 다 provider 를
내고 `implementation` 이 trait → impl **둘**(피커의 첫 실사례), `typeDefinition` 은 `Box<dyn Shape>` 에서 **툴체인 소스**(`~/.rustup/…/boxed.rs`) 셋을 낸다 —
root 밖 행이 실제로 선다(§8.2l 「루트 밖」 제목·고르면 알림) · tsgo 는 `declarationProvider` 가 **없고** 그래도 물으면 `-32600 InvalidRequest` → **capability 로
막는다**(없으면 무동작 + 알림 「이 서버는 지원하지 않습니다」) · clangd 는 `declaration` 이 헤더(`shape.h`)로 간다. `LocationLink[]`(tsgo)·`Location[]`
(둘) 다 온다 — `locationsFromResult` 가 이미 받는다. ③ **키**: VS Code 의 `⌘F12`(Go to Implementation)는 편집기 컨텍스트 표에서 ⑵ `⌘` 예외인데 `ETX4` 가
*"예외는 반드시 편집 가능한 문서를 요구한다"*(비교 뷰에서 전역을 가로채지 않게) 고 정해 두었고 이동은 읽기 전용에서도 되어야 한다 — 모순이라 **키를 안 맨다**.
셋 다 팔레트 명령만(「Editor: Go to Implementation / Type Definition / Declaration」). 키가 필요해지면 그 절의 규율을 먼저 고친다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **트리거** | `goto_implementation`·`goto_type_definition`·`goto_declaration` — 팔레트만. caret 자리 offset | ③ |
| **capability** | `textDocument.{implementation,typeDefinition,declaration}{linkSupport: true}`. 서버의 `{implementation,typeDefinition,declaration}Provider`(bool·객체)를 읽어 **없으면 요청하지 않고** 알림 `nav_unsupported`(어느 명령인지 이름을 싣는다) | ② tsgo 의 `-32600` |
| **요청** | id 칸 `13e8`(구현) · `14e8`(타입 정의) · `15e8`(선언) — §8.2a 표에 셋 더. 응답은 지금 기다리는 seq 일 때만; 되묻기(`content modified`)·0/1/2+ 처리는 §8.2l 의 `editor_references` 가 **그대로**(요청 종류만 든다) | ① |
| **피커** | 같은 `reference_picker`·같은 오버레이. 프롬프트는 명령별(「구현 N개」·「타입 정의 N개」·「선언 N개」) | ① |
| **하지 않는 것** | `⌘F12` 키(③) · 세 결과의 병합 뷰 · peek | 다음 |

**구현이 계약에 되먹인 것.** ① 캡처 실측(rust-analyzer): 구현 → 「구현 2개」 피커(`impl Shape for Circle {` :8 · `Square` :12), 타입 정의 →
「타입 정의 3개」에 **루트 밖 둘**(`…/library/alloc/src/boxed.rs`·`alloc.rs`)이 §8.2l 규율대로 제목 「루트 밖」으로 선다 — 그 행을 고르면 알림. ② 판정자
픽스처(`SmtFixture`)가 `git_repo` 에 `open()` 의 스택 버퍼를 넘기고 있었다 — 이동을 안 하는 SMT·FLD·SAV 에선 안 보이다가 `REF2` 의 `withinNavRoot`
가 죽은 메모리를 「루트 밖」으로 읽었다 → 픽스처가 root 를 소유하고 `ready()` 가 자기 주소로 다시 건다(값 반환이라 `open` 안에서 잡으면 사본의 주소다).

**관측점**: `LSJ19`(순수: capability 셋·요청 셋·id 칸 13~15e8·classify·provider 파싱) · `REF2`(제품 경계: 가짜 서버 — 구현 둘 → 피커(프롬프트 「구현 2개」) ·
타입 정의 하나 → 이동 · 선언 provider 없음 → 요청 0·알림 · 종류가 갈린 응답은 서로 안 섞인다 · 구현 0 → 구현의 문구 · 서버 없음은 무동작) · `REF3`(provider 를
내는 서버에선 선언 요청이 나간다). 캡처 훅 `MARU_FORCE_REFERENCES=<implementation|type_definition|declaration>`.

**적대적 검증(2026-09-22, 1~5회차 · 변이 18)**: 1회차 순수 8 → 0 · 2회차 제품 6 → 1(+컴파일 오류로 죽은 둘은 의미 변이로) · 3회차 배선 4 → 1 · 4회차 3 → 1 ·
5회차 1 → 0. 판정자 보강 둘, 등가 하나:
- **B3** 서버 없음도 「미지원」으로 알림 — `lsp.enabled = false` 에서 알림 0·요청 0 을 잰다(다른 LSP 명령과 같은 「무동작」).
- **B6** 없음 알림이 종류를 모름(참조 문구) — 같은 **수**로는 안 갈려 `notice.message == impl_none` 을 잰다.
- **C1** 종류별 seq 를 references 의 것과 나눠 씀 — 응답 대조는 `(칸, seq)`+`waiting_kind` 라 관측이 같다 → 등가, id 표의 뜻으로 두고 주석.

**적대적 검증 6~12회차(사용자 요청 「5회 반복」 · 새 변이 28 — rpc 가장자리 6 · 되묻기·종류 결합 6 · 배선 6 · 픽스처·훅·가짜 서버 5 · 응답 상태·프롬프트 5)**:
6회차 6 → 0 · 7회차 6 → 3 · 8회차 6 → 2 · 9회차 5 → 3 · 10회차 5 → 1 · 11회차 재실행 9 → 6 · 12회차 재실행 6 → 3(등가 셋). 판정자 보강 여섯:
- **E4** 미지원 알림의 명령 이름 — 알림 열림만 재고 문구를 안 봤다 → `nav_unsupported` 에 「Go to Declaration」이 든 문구를 비교.
- **E6** 구현에서의 되묻기 — `REFBUSY` 가 참조에만 걸려 있었다 → 가짜가 세 method 에도 `-32801` 을 내고, 구현이 상한(8)까지 되묻은 뒤 구현의 문구.
- **E2** 되묻기 예약이 익었는데 요청을 못 보내는 갈래(서버가 꺼짐) — 상한 경로와 다른 문구 자리 → `lsp.enabled = false` 뒤 tick 으로 그 알림이 구현의 문구.
- **F2** implementation provider 를 typeDefinition 키로 읽음 — 가짜가 둘 다 내어 안 갈렸다 → `REF4`(`MARU_FAKE_LSP_NOTYPEDEFCAP=1`: 타입 정의만 없는 서버).
- **F5** `typedef_none` 이 `impl_none` 문구 — 영문 표만 비교해 **한국어 표**를 바꾼 변이가 살았다 → `tIn(.en/.ko)` 로 두 언어 표 모두, 참조·선언과도 갈림.
- **H2** 타입 정의 프롬프트가 구현의 키 — 타입 정의 둘이 피커를 여는 사례가 없었다 → 가짜 `REFTD2` 로 둘 → 「타입 정의 2개」.
- 등가(주석·기록): **G2** 캡처 훅이 종류를 무시 — 판정 밖(캡처 전용) · **G3** provider 없는 가짜가 `-32600` 대신 답함 — 클라이언트가 그 method 를 **안 보내므로** 관측
  불가 · **G5** 가짜 `LocationLink` 에 `targetSelectionRange` 없음 — 파서가 `targetRange` 로 내려가 같은 위치.

### 8.2n LSP 2단 ⑬ — 인레이 힌트 (2026-09-22, 계획 공격 셋 뒤의 결정)

**계획 공격이 드러낸 것.** 렌더 쪽 결정(열 규칙·캐시·편집 결합)은 [visual-mapping §4.1h](native-editor-visual-mapping.md) 가 소유한다. 여기는 서버와의
계약이다. **실측(2026-09-22)**: rust-analyzer `inlayHintProvider{resolveProvider}`, 로드 뒤 250 ms, 타입 힌트(`: Vec<i32>`·`: impl Iterator<Item = i32>`)·
파라미터 힌트(`a:`·`b:`), `label` 이 **조각 배열**(`location` 포함)·`paddingRight`·`textEdits`·`data`; 로드 중엔 `-32801`; 범위 끝이 줄 수를 넘으면
`-32603 Invalid offset` — 끝은 **마지막 줄까지**. tsgo: 설정(`workspace/didChangeConfiguration` 의 `typescript.inlayHints.*`)을 **줘야** 낸다 — 기본은
`null`. clangd: `r:` 파라미터 힌트, `paddingRight`.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **capability** | `textDocument.inlayHint{dynamicRegistration: false}` · `workspace.inlayHint{refreshSupport: true}`. 서버의 `inlayHintProvider`(bool·객체)를 읽는다 — 없으면 힌트 없음 | LSP 3.17 · 실측 ① |
| **refresh** | 서버 → 클라이언트 `workspace/inlayHint/refresh` 는 **받는다**(§8.2a 「전부 거부」의 예외): `result: null` 로 답하고 그 클라이언트의 모든 편집기 힌트를 `dirty` 로 — 지금 힌트는 그대로 두고(깜빡임 없이) 다음 프레임에 다시 묻는다. 대기 중이면 그 응답이 든 뒤 한 번 더 묻는다 | 실측 ① |
| **서버 설정** | 언어 서버 표에 「설정 블롭」 칸: TS 계열은 `initialized` 뒤 `workspace/didChangeConfiguration{settings: {typescript: {inlayHints: {parameterNames: {enabled: "all"}, variableTypes, functionLikeReturnTypes}}}}` 를 한 번 보낸다(안 주면 tsgo 가 `null`). 다른 서버는 없음 | 실측 |
| **요청** | `textDocument/inlayHint{range}`, id `16e8+seq`. 범위·시점은 semantic 2층(§8.2i)과 같다: 보이는 원본 줄 ± 20, 프레임마다 판정, 마지막 편집 뒤 120 ms, 한 번에 하나, version 을 단다. 끝은 `min(hi+1, 줄 수)`(반열림, 줄 수를 안 넘긴다) | `-32603` 실측 |
| **응답** | version 다르면 버리고 다시; `-32801`·오류·`null` 은 버리고 조용 뒤 다시(배수 없음 — semantic 과 같다). 항목: `position`(줄, 서버 인코딩 글자) → 줄 안 byte(`position.offsetOf`), `label`(문자열 또는 조각 배열 — `value` 를 잇는다), `paddingLeft/Right` → 공백 하나, `kind` 는 안 쓴다. 정제·상한은 §4.1h. 상한 **2,000 힌트** | ② |
| **편집 중** | 힌트용 shift(경계 = 뒤 — §4.1h). 범위를 모르는 편집(`undoGroupSpan` 이 `null` — 보통의 undo/redo 는 범위를 알아 민다)은 전부 버린다 | §4.1h |
| **하지 않는 것** | resolve(`tooltip`·`location`) · 힌트 호버/클릭(정의로 이동) · `textEdits`(더블클릭 삽입) · 종류별 켜고 끄기 설정 · 미니맵(§6 그대로) | 다음 |

**구현이 계약에 되먹인 것(2026-09-22).** ① **refresh 없이는 rust-analyzer 힌트가 영영 안 온다** — 첫 캡처가 빈 화면이었다: 서버가 뜬 직후의 첫
요청에 rust-analyzer 는 오류가 아니라 **빈 배열 `[]`** 을 내고(색인 전), 색인이 끝나면 `workspace/inlayHint/refresh` 를 보낸다. 초판은 refresh 를
「다음」으로 미루고 거부했으므로 `[]` 가 정답으로 들어 다시 묻지 않았다. 계약을 바꿨다(위 「refresh」 행) — 프로브가 8 s 를 기다렸다 물어 못 본 갈림이다.
② **tsgo 는 제품에서 죽어 있었다**(§8.2a 「`initialized` 의 `params`」) — 설정 블롭이 아니라 그 앞 통지가 문제였다. 고친 뒤 캡처: `r: 1`·`s: 2`·`...data:`
파라미터 힌트와 tsgo 의 접힘 마커가 처음으로 제품에 섰다. ③ **보통의 undo/redo 는 범위를 안다**(`undoGroupSpan`) — 「범위 모름 = 전부 버림」은
`null` 일 때뿐이고 판정자 초판이 그 반대를 적었다가 빨개졌다(위 「편집 중」 행 정정). ④ **`diff_frame.Side.line_inlays` 가 `frame.Props` 로 안 넘어가고
있었다** — 순수 판정자(INL1~5)는 `content` 를 직접 불러 초록이었고, 제품 경계 `INL9` 의 첫 실행이 잡았다(판정자는 제품 경계를 넘어야 한다). ⑤ 와이어를
보는 법: `MARU_LSP_SERVER_OVERRIDE=<tee 래퍼>` 로 서버 stdin/stdout 을 파일에 떠 두면 프로브와 제품의 차이가 바로 보인다(stderr 는 로그에 없다).

**관측점**: `INL1~INL5`(순수 `content`: 전개·열·hit·행 수·런 색) · `INL6~INL8`(순수 `inlay`: decode·provider·shift) · `INL9`(제품 경계: 요청 창·정렬·프레임
글자·dim 색·hit·caret·편집 밀기·120 ms·낡은 version·undo 는 밀기·`null` 은 비움·L3 폭) · `INL10`(provider 없음·오류 되묻기·null·랩 행 증가) ·
`INL11`(refresh 를 `null` 로 답하고 되묻기 · refresh 뒤 오류에도 `dirty`) · `INL12`(순수: 랩 경계에 걸친 힌트에서 행 시작이 머문다 · cluster 안 앵커는
전개·열 둘 다 버린다) · `INL13`(창 밖 스크롤이면 version 이 같아도 되묻고 덮인 안에선 안 묻는다) · `LSPB9` ⑷(TS 설정 블롭 1회) · `LSJ*`(id 칸 16e8).
가짜 서버 표식 `INLSTALL`·`INLERR`·`INLNULL`·`INLREFRESH`, `MARU_FAKE_LSP_NOINLAYCAP=1`, 범위 끝이 줄 수를 넘으면 `-32603`(rust-analyzer 꼴),
`initialized` 의 `params` 가 객체가 아니면 `ServerNotInitialized`(tsgo 꼴).

**캡처가 잡은 마지막 결함(2026-09-22, 사용자 지적).** 실서버 캡처에서 `console.log(...data: s.area(), c.area())` 의 `a` 만 색이 달랐다 —
`syntax_colors` 가 byte→열을 힌트 없이 환산해 **색만 힌트 폭만큼 왼쪽으로** 밀려 있었다(1층 tree-sitter·2층 semantic tokens 둘 다 — 병합 뒤
한 번 환산하므로 자리는 하나였다). `columnsAtOffsetsWith` 로 바꿨고(§4.1h 「규칙 하나」), 줄 예산을 재는 본문 열 수는 세 소비자(렌더 창·색·L3 폭)가
`inlayViewCols` 하나를 쓴다. 판정자: `INL9` 가 힌트 뒤 `1` 의 색 **열**(11 + 5 = 16)을 못 박는다 — 변이로 빨개지는 것을 확인했다.

**적대적 검증(2026-09-22, 1~6회차 · 변이 54)**: 1회차 순수 `content` 14 → 생존 6 · 2회차 순수 `inlay` 11 → 0 · 3회차 제품 `editor_inlay` 15 → 0 ·
4회차 배선 13 → 2 · 5회차 재실행 16 → 5 · 6회차 재실행 2 → 0. **결함 하나를 잡았다**: A11 「행 시작 걸음이 걸친 힌트에서 머물지 않는다」가
살아남아 판정자를 세우니(`INL12`) **제품이 빨갰다** — `inlayColsAt` 가 지나가며 첨자를 올려, 머무는 행에서 다음 행이 같은 힌트를 다시 못 먹고
힌트 폭만큼 앞 byte 에서 시작했다(`abcd: intefgh` 6열 랩의 셋째 행이 `h` 가 아니라 줄 끝). 걸치면 첨자도 되돌린다(A13 이 그 회귀). 판정자 보강
아홉: `INL2` seek(A8) · `INL9` 줄 예산 셋(C7·C14·C15)·줄 끝 힌트 열(C8)·그려진 caret 막대 열(D10)·호버 앵커 열(D7)·L3 폭(C11) · `INL10` 행 수 캐시
세대(D3) · `INL13`(C2). **등가 셋**(코드 주석): A5 hit 걸음의 행 끝 break(없어도 루프 뒤 `return i`) · A10 화면 밖 힌트 폭 누적(호출자가 곧 멈춘다) ·
A9 `view()` 의 seek 가드(`expandLine` 가드와 이중 방어 — 하나만 지우면 등가). 러너 오탐 둘을 겪었다(§ 검증 도구부터 검증): 내가 도중에 넣은 판정자의
컴파일 오류가 3회차 일곱을 「생존」으로, nohup 의 `external_tty` 거짓 실패가 1회차 여섯을 「죽음」으로 찍었다 — 변이마다 원문 출력을 남기고 첫 FAIL 이
의도한 판정자인지 읽었다. C1·C2·C7·C11·D3·D5·D6·D9 는 첫 꼴이 컴파일 오류(미사용 변수)라 의미 변이로 바꿔 다시 돌렸다.

### 8.2o LSP 2단 ⑭ — 심볼 2층 `documentSymbol` (2026-09-22, 계획 공격 셋 뒤의 결정)

**표시는 이미 셋 다 있다**([native-editor-ui.md](native-editor-ui.md) §7.5 — 밴드 체인 · `⇧⌘O` 피커 · 체인 마디의 형제 목록). 값이 **1층(tree-sitter)뿐**이라
`symbol_kinds` 가 없는 문법(markdown·json·css·html)에서는 늘 비었고, C 계열의 `declarator` 사슬처럼 문법마다 규칙을 우리가 다시 적어야 했다. 이 조각은
같은 목록을 **서버가 채우게** 한다 — semantic 2층(§8.2i)·접힘 3층(§8.2j)과 같은 층 규율이다.

**실측(2026-09-22, 프로브 + 제품 프레임).** 넷 다 `documentSymbolProvider: true` 이고 **계층형 `DocumentSymbol[]`** 을 낸다(평탄 `SymbolInformation[]` 은 하나도 없었다):
rust-analyzer 6 ms(`detail` 이 시그니처, `selectionRange` 가 이름) · tsgo 39 ms(클래스 안 메서드·생성자 파라미터까지 — `r` 은 생성자 **안**인데 형제로 온다) ·
typescript-language-server 10 ms(**문서 순서가 아니다** — `c`·`Circle`·`s`·`Shape` 순) · clangd 0 ms(`struct` 필드 포함, `detail` 이 타입).

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **capability** | `textDocument.documentSymbol{dynamicRegistration: false, hierarchicalDocumentSymbolSupport: true, symbolKind.valueSet: 1..26}`. 서버의 `documentSymbolProvider`(bool·객체)가 없으면 2층은 없다 | LSP 3.17 |
| **요청** | `textDocument/documentSymbol{textDocument}` — **범위가 없다**(문서 단위, `foldingRange` 와 같은 꼴), id `17e8+seq`. 시점: 서버가 ready 된 뒤 한 번, 그 뒤엔 편집이 조용해지고(120 ms) `dirty` 일 때. 한 번에 하나, version 을 단다 | §8.2j 와 같은 시계 |
| **응답 → 목록** | `DocumentSymbol` 트리를 **문서 순서로 평탄화**한다: `range` → 전체 범위, `selectionRange` → 이름 범위, `start_row`, `depth` 는 **포함 관계로 다시 센다**(서버 nesting 을 그대로 믿지 않는다 — tsgo 가 생성자 안의 파라미터를 형제로 낸다), 정렬은 `(start asc, end desc)`(typescript-language-server 가 순서를 안 지킨다). `kind` 는 `SymbolKind` 정수를 **우리 어휘**로 접는다(표는 한 자리 — `lsp/symbols.zig`) | 실측 |
| **자기 검산** | 이름 범위에서 읽은 **문서 글자 = 서버가 준 `name`** 일 때만 항목을 든다. 아니면 **그 심볼 `range` 안에서 이름을 찾아** 쓰고(tsgo 는 생성자의 `selectionRange` 를 빈 범위로 낸다), 거기에도 없으면 버린다(낡은 응답·인코딩 오류가 밴드에 「지금 어디」를 거짓으로 적지 못하게) | §7.5 「조용히 거짓말」 · 실측 |
| **편집 중** | **민다가 아니라 버린다** — 편집 통지가 오면 그 문서의 2층을 비우고 1층으로 돌아간다. 1층은 증분 파싱이라 즉시 옳고, 심볼 체인은 색과 달리 **틀리면 거짓말**이다(semantic 2층이 미는 것과 갈리는 자리) | §7.5 |
| **어느 층이 이기나** | 2층이 있으면 **통째로** 2층이다(병합하지 않는다 — 항목이 두 배가 되고 어휘가 둘이 된다). 비었거나(`[]`·`null`) 없으면 1층 | 계획 공격 ① |
| **상한** | 심볼 2,000 · 깊이 32 · 이름 256 byte. 넘으면 거기까지만 든다 | §8.2i 와 같은 규율 |
| **하지 않는 것** | 평탄 `SymbolInformation[]`(세 서버 모두 안 낸다 — 오면 카운터만 올리고 1층 유지) · `workspace/symbol`(프로젝트 심볼) · `detail` 표시 · `tags`(deprecated 취소선) · 아웃라인 도크(도크 배관이 선행) · 미리보기(N2) | 다음 |

**구현이 계약에 되먹인 것(2026-09-22).** ① **`symbolKind.valueSet` 을 `u8` 배열로 냈더니 JSON 문자열이 됐고**(Zig `Stringify` 의 규칙) tsgo 가
`cannot unmarshal JSON string into []SymbolKind` 로 **`initialize` 를 통째로 거부**해 세션 전체가 죽었다 — 진단도 힌트도 안 왔다. `i32` 로 고쳤다.
**같은 부류의 두 번째 사고**(§8.2a 의 `initialized` params `[]`)이고, 둘 다 `MARU_LSP_SERVER_OVERRIDE` 의 `tee` 래퍼로 와이어를 떠서 잡았다 —
**capability 를 늘릴 때는 제품이 실제로 보낸 프레임을 한 번 읽는다**가 규율이다. ② **`selectionRange` 가 빈 범위인 서버가 있다**(tsgo 의
생성자: `2:4-2:4`) → 자기 검산이 그 항목을 통째로 버렸다. 이름을 **그 심볼 `range` 안에서 찾아** 쓰고, 거기에도 없을 때만 버린다(위 표 정정).
③ **1층 provider 를 전제하지 않는다** — 피커의 「연다/못 연다」 판정과 행 만들기가 `st.provider` 를 먼저 요구해서, 문법이 없는 언어에서는 2층이
있어도 안 열렸다. 2층이 유효하면 1층 상태를 안 본다. ④ 캡처 harness: 강제 상태 훅이 없으면 앱이 **유휴로 프레임을 멈춰** 서버 응답 뒤의
tick 이 아예 안 돈다(프레임 6개로 끝났다) — 2층 캡처는 `MARU_FORCE_EDITOR_CARET` 같은 훅과 함께 찍는다.

**적대적 검증(2026-09-23, 1~5회차 · 변이 42)**: 1회차 순수 12 → 생존 2 · 2회차 제품 9 → 4 · 3회차 배선 11 → 3 · 4회차 재실행 10 → 2 · 5회차 재실행 2 → 0.
**보강한 판정자 일곱**: `DSY7`(같은 byte 시작이면 넓은 것이 먼저 — 뒤집히면 체인이 거꾸로) · `DSY8`(유효한 `selectionRange` 가 「범위 안 첫 등장」을
이긴다 — 주석에 같은 이름이 앞서 있는 자리) · **`LSJ20`**(`initialize` JSON 의 **모양** — `valueSet` 이 정수 배열, `initialized.params` 가 객체: 세션을
두 번 죽인 그 결함을 판정자가 잡게 했다) · `DSY4` ⑶⑷(두 층이 **다른 답을 내는 자리**로 체인을 잰다 — 가짜의 범위는 그 줄, 1층 함수 범위는 본문 전체) ·
`DSY4` ⑹(대기 중 편집 → 낡은 응답 버림) · `DSY5` ⑷(가짜 `DSYERR` — 오류 뒤 조용 시계) · `DSY9`(문서 둘: 응답은 그 seq 를 기다린 Term 에만) ·
`DSY10`(1층이 비는 문서에서도 피커가 선다). **등가 셋**(코드 주석): `fresh` 의 version 검사와 `onEdit` 의 `version = 0`(편집이 목록을 비우므로 이중
방어) · 가짜가 순서를 지켜 내는 변이(정렬은 순수 판정자가 잰다). 컴파일 오류 꼴 다섯(미사용 변수)은 의미 변이로 바꿔 다시 돌렸다.

**관측점**: `DSY1~DSY3`·`DSY6~DSY8`(순수: 평탄화·포함 depth·정렬·자기 검산·빈 `selectionRange` 회복·provider·평탄 꼴·상한) · `DSY4·DSY5·DSY9·DSY10`(제품 경계: ready 뒤 한 번 묻고 밴드 체인·피커가 2층으로 서며,
편집하면 1층으로 돌아갔다가 조용한 뒤 다시 묻는다; 낡은 version·오류·provider 없음·빈 응답·평탄 꼴·문서 둘·1층이 비는 문서). 가짜 서버 표식은 `DSYNONE`(빈 목록)·`DSYFLAT`(평탄 꼴)·`DSYSTALL`(무응답)·`DSYERR`(`-32801`)·`DSYBAD`(이름이 문서와 다른 항목),
`MARU_FAKE_LSP_NOSYMCAP=1`(provider 없음).

### 8.2p LSP 2단 ⑮ — 같은 낱말 강조 `documentHighlight` (2026-09-23, 계획 공격 셋 뒤의 결정)

**caret 아래 심볼이 이 문서 어디에 또 있나**를 서버에 묻고, 그 자리를 §5 스팬 층의 **또 하나의 마크 소스**로 깔아 준다. 검색(§5.1)과 다른 축이다 —
검색은 **글자**를 찾고 이것은 **심볼**을 찾는다(주석·문자열 속 같은 글자는 안 걸린다).

**실측(2026-09-23, 프로브).** 셋 다 `documentHighlightProvider: true`. rust-analyzer 247 ms(`kind` 가 **없는** 항목과 `2`(Read) 가 섞여 온다) ·
tsgo 32 ms(`2`/`3` 로 읽기·쓰기를 가른다) · clangd 1 ms(전부 `1`(Text)). 즉 **`kind` 는 서버마다 있고 없고 다르다**.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **capability** | `textDocument.documentHighlight{dynamicRegistration: false}`. 서버의 `documentHighlightProvider`(bool·객체)가 없으면 이 축은 없다 | LSP 3.17 |
| **언제 묻나** | caret 아래가 **낱말일 때만**(`selection.wordRangeAt` — §5.1 이 「낱말 경계의 소유자」로 못 박은 그 함수, 새 규칙을 만들지 않는다). **선택이 있으면 안 묻는다**(그 칸은 선택 강조가 이긴다). caret 이 멈추고 150 ms, 편집 뒤에는 조용해진 뒤. 같은 `(version, 낱말 범위)` 면 다시 안 묻는다 | 계획 공격 ① |
| **요청** | `textDocument/documentHighlight{textDocument, position}`, id `18e8+seq`. 한 번에 하나 | LSP 3.17 |
| **응답** | `DocumentHighlight[]` → 문서 byte 범위 목록(정렬·중복 제거, 상한 500). **`kind` 는 안 쓴다** — 서버마다 없거나 다르고, 읽기·쓰기를 색으로 가르면 없는 서버에서 화면이 갈린다(다음) | 실측 |
| **대조** | 요청 때의 `document_state.State.notifications.lsp_version` **과** 요청 때의 **낱말 범위**가 지금과 같아야 든다 — caret 이 다른 낱말로 간 뒤 온 답은 그 낱말을 강조하는 거짓말이다 | §8.2b 와 같은 규율 |
| **편집 중** | **버린다**(밀지 않는다) — 심볼 2층(§8.2o)과 같은 이유. 편집 뒤 조용해지면 caret 자리로 다시 묻는다 | §8.2o |
| **그리기** | `frame.Props.occurrence_marks`(`search_marks` 와 같은 축). 색은 새 역할 `occurrence` 하나이고 테마에서 파생한다(`syntax_theme.occurrenceFromTheme` — diff·진단과 같은 계열). **우선순위: caret > 선택 > 검색 현재 > 검색 > 같은 낱말** — 가장 약하다 | §5.1·§4.1g |
| **하지 않는 것** | 읽기/쓰기 색 구분(`kind`) · 서버 없을 때의 **낱말 기반 폴백**(검색 ⌘F 가 그 자리다) · 설정으로 끄기 · 미니맵 표시(§6) · 스크롤바 마커(§4.1a — 검색만) | 다음 |

**구현이 계약에 되먹인 것(2026-09-23).** ① **caret 이 낱말에 «닿아» 있으면 그 낱말이다** — 실서버 캡처에서 `scale|`(낱말 끝 바로 뒤, 타이핑 뒤의 보통
자리)에 강조가 안 섰다: `wordRangeAt` 은 더블클릭 규칙이라 그 자리의 **뒤** 글자를 본다. 뒤가 낱말이 아니면 앞 글자를 본다(`wordAtCaret`). ② **낱말 밖으로
나가도 비우지 않는다** — 처음엔 비웠는데 `version`·낱말 키가 남아 같은 낱말로 돌아오면 「이미 답이 있다」로 판정돼 **영영 안 떴다**(적대적 B9 가 드러냈다).
그리기는 `spans()` 의 낱말 대조가 이미 가리므로 캐시를 남기고, 돌아오면 요청 없이 곧바로 선다. ③ 캡처 실측: 파라미터 `scale` 과 사용처 둘 다 배경이
`(32,32,32)`(바탕 `(16,16,16)`), 다른 낱말은 그대로 — 가장 약한 배경이라는 계약이 화면에서도 성립한다.

**적대적 검증(2026-09-23, 1~4회차 · 변이 38)**: 1회차 순수 6 → 생존 2 · 2회차 제품 10 → 7(컴파일 셋 포함) · 3회차 배선·렌더 9 → 4 · 4회차 재실행 13 → 2.
**결함 하나**(위 ②). **판정자 보강**: `OCH1` 시작 순 ≠ 끝 순인 쌍(A6) · `OCH2` 서로 다른 범위로 상한(A5 — 같은 범위만 주면 중복 제거가 가렸다) ·
`OCH3` 편집 직전 값과 비교한 비움 수·저장소 자체가 비었는가(B7 — 앞 갈래가 카운터를 이미 채웠다) · 낱말 밖→복귀는 요청 없이 다시 선다(B9) ·
**그려진 quad** 의 `occurrence` 색·알파를 센다(C5·C8 — 마크 빌더를 직접 부르면 배선이 안 잡혔다) · `OCH4` 비교 뷰 · **utf-16 협상에서 비ASCII 앞의
낱말**(C4 — 가짜가 협상한 인코딩을 따르게 고쳤다: 기본은 utf-8 이라 ASCII 픽스처로는 byte = 글자였다). **등가 둘**(코드 주석): 비교 뷰 가드(`readyClientFor`
도 거절 — 이중 방어) · 선택과의 그리기 순서(선택이 있으면 강조를 안 그려 둘이 공존하지 않는다). 판정자 이름은 `OCH` 다 — `DHL` 은 비교 뷰 판정자가 이미 쓴다.

**되먹임(2026-09-23, sticky scroll 작업 중 발견).** 프레임의 op 합계에서 **같은 낱말 강조 몫(`occ_ops`)이 빠져 있었다** — 뒤 층의 자리는 그 몫을
세는데 반환 개수는 안 세서, 강조가 N 개면 **끝 op N 개(세로·가로 막대·미니맵의 끝)가 잘렸다** — 강조가 선 동안 막대가 사라졌다. `OCH3` 는 강조 quad
만 세고 막대는 안 봤다. `OCH5`(표식 하나가 op 를 정확히 하나 늘리고 마지막 op 는 막대다)가 고치기 전 빨갰다(`expected 25, found 24`).

**관측점**: `OCH1~`(순수: 응답 → 범위 목록, 정렬·중복 제거·상한·utf-16·provider) · `OCH3~`(제품 경계: caret 이 낱말에 멈추면 묻고 마크가 서며,
선택이 있으면 안 묻고, 편집하면 사라졌다가 조용한 뒤 다시; 낡은 version·낡은 낱말·빈 응답·provider 없음). 가짜 서버 표식 `DHLNONE`·`DHLSTALL`·`DHLERR`,
`MARU_FAKE_LSP_NOHLCAP=1`.

### 8.2q LSP 2단 ⑯ — 구조 기반 선택 확장 `selectionRange` (2026-09-23, 적대적 검증 아홉 회차 뒤의 결정)

**선택을 구문 단위로 한 단계씩 넓히고 좁힌다** — 낱말 → 식 → 문장 → 블록 → 함수 → 파일. VS Code 의 `editor.action.smartSelect.expand/shrink` 와
같은 기능이다. [native-editor](native-editor.md) §12 가 「계약 밖 — 소비처만 없다」로 두고 **상태 모양**(커서마다 범위 스택 + 인덱스, `Selection` 밖,
커서가 움직이면 버린다)을 미리 적어 둔 그 항목이고, 이 절이 그것을 계약 안으로 올린다.

**실측(2026-09-23, 프로브).** 셋 다 `selectionRangeProvider: true` · 위치 **여럿을 한 요청**에 넣으면 위치 수만큼 답한다(tsgo 38 ms · clangd 1 ms ·
rust-analyzer 2 ms, 5표본 17~59 ms). ① **clangd 는 주석·전처리 줄에서 빈 범위 하나만** 준다(부모 없음 — 주석 셋·`#include` 에서 전부; 연산자 사이
공백·문자열·`}` 뒤는 사슬이 온다, Apple clangd 17). tsgo 는 같은 자리에서 본문·함수로 곧장 간다. ② **caret 이 낱말 끝 바로 뒤**(`a|`)면 **tsgo 는
그 식별자를 건너뛰고** 바깥 식부터 준다 — clangd·rust-analyzer 는 식별자부터 준다. 낱말 **시작**(`|a`)으로 물으면 셋이 같다. ③ 문서 밖 위치가 하나
섞이면 clangd(`-32001`)·rust-analyzer(`-32603`)는 **요청 통째로** 오류를 낸다(tsgo 는 답한다) — caret 이 설 수 있는 자리(주석·줄 끝 공백·빈 줄·EOF)
에서는 오류 0.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **capability** | `textDocument.selectionRange{dynamicRegistration: false}`. 서버의 `selectionRangeProvider`(bool·객체)가 없으면 서버 축은 없고 1층만 쓴다 | LSP 3.17 |
| **트리거** | `expand_selection` — `⌃⇧⌘→` · `shrink_selection` — `⌃⇧⌘←`(VS Code mac 주 키) · 팔레트 「Editor: Expand Selection / Shrink Selection」. `needs_editable = true` — 비교 뷰에서는 컨텍스트가 지고 지금 동작(`⌃` 무시 → `⇧⌘→` 줄 끝 선택)으로 떨어진다. 읽기 전용 파일은 `read_only` 가 다른 축이라 동작한다. **VS Code 보조 키 `⌃⇧→` 는 안 맨다** — macOS 시스템 단축키 둘(82·249)이 그 chord 에 켜져 있고 가로채는지는 실측으로 못 가렸다 | [키 계약](key-input-and-shortcuts.md) 「`⌃⇧⌘←/→`」 |
| **기준 자리(커서마다)** | 선택이 있으면 **그 선택**. 빈 caret 이 낱말에 **닿아** 있으면(§8.2p `wordAtCaret` 규칙 — 뒤 글자, 아니면 앞 글자) **그 낱말의 시작**으로 묻는다. 아니면 caret 자리 | 실측 ② |
| **단계의 원천** | ⑴ **서버** — 한 요청에 커서 전부의 위치(id `19e8+seq`), 응답 `SelectionRange[]` 의 `parent` 사슬을 평탄화(위치당 상한 256) · ⑵ **tree-sitter** — `Provider.enclosingRanges`(기준 범위를 품는 노드부터 뿌리까지, byte 로만 읽는다) · ⑶ **낱말** — 하위 낱말(`_` 경계·소문자→대문자 전환) · 낱말(`selection.wordRangeAt` — [visual-mapping](native-editor-visual-mapping.md) §5.1 이 낱말 경계의 소유자) · 공백뿐인 줄 · **문서 전체**. 셋을 모아 **품는 순서로** 사슬을 세우고(안쪽부터, 앞 단계를 품고 같지 않은 것만 — 어긋난 범위는 버린다) 기준 범위보다 넓은 것만 남긴다 | VS Code `provideSelectionRanges` 의 동작 |
| **1층을 쓰는 때** | 커서마다: 준비된 서버가 없거나 provider 가 없거나 · 오류·시간 초과 · **서버 사슬에 기준 범위보다 넓은 것이 하나도 없을 때**(실측 ① — clangd 주석). tree-sitter 는 **트리가 있고 `editor_syntax.pending` 이 거짓일 때만** — 여는 파싱이 끊긴 동안 트리는 없거나(§2.1a) 틀릴 수 있었다(#3886) | 실측 ① · [layering](native-editor-layering.md) §2.1a |
| **줄 단계** | 한 단계가 **다른 줄로 넘어갈 때** 그 앞 단계의 줄들을 「앞뒤 공백을 뺀 줄」과 「줄 전체」로 한 번씩 끼운다(앞 단계를 품고 다음 단계에 품기는 것만) | VS Code `selectLeadingAndTrailingWhitespace`(기본 켬)의 동작 |
| **대기** | 첫 키에 서버에 묻고 답을 기다린다(실측 17~59 ms). 기다리는 동안 더 누른 키는 **순 걸음**(확장 +1 · 축소 −1)으로 쌓았다가 답이 오면 한 번에 옮긴다. 답은 **보낼 때의 (`document_state.State.notifications.lsp_version`, 선택들)** 이 지금과 같을 때만 든다 — 다르면 버린다. **500 ms** 안에 안 오면 1층으로 세우고 늦은 답은 버린다(서버가 멈춰도 키가 죽지 않는다) | 실측 · 계획 공격 |
| **상태** | Term 의 `editor_smart_select` — 커서마다 범위 스택 + 인덱스, 그리고 **세운 뒤의 (`document_state.State.notifications.lsp_version`, 선택들)**. 다음 키에서 그 둘이 지금과 같고 스택 수가 커서 수와 같을 때만 잇는다 — 아니면 지금 선택에서 새로 세운다. 이 한 대조가 「커서가 움직였다」와 「caret 을 안 옮기는 편집(포맷 등)」을 둘 다 잡는다(`notifyDocumentEdit`가 새 revision에서 문서 version을 올린다) | native-editor §12 · 적대적 1회차 「구멍」 |
| **멀티 커서** | 커서마다 스택. 옮긴 뒤 `selection.mergeOverlapping`(맞닿아도 합친다 — maru 규칙, VS Code 는 겹칠 때만)을 거치고 **합친 뒤의 선택**을 저장한다 — 합쳐져 수가 줄면 다음 키는 새로 세운다 | [문서 모델](native-editor-document-model.md) §3.2 |
| **옮긴 뒤** | anchor = 범위 시작, focus = 끝 · `breakUndoGroup` · `revealPrimaryCaret`. 축소는 인덱스 −1, 0 에서는 제자리 · 상태가 없으면 축소는 무동작 | VS Code |
| **하지 않는 것** | 보조 키 `⌃⇧→` · 비교 뷰(축이 둘 — [visual-mapping](native-editor-visual-mapping.md) §4.1g) · 설정(하위 낱말·줄 단계 끄기) · 메뉴 항목 · 괄호 기반 provider(1층 tree-sitter 가 그 자리다) | 다음 |

**VS Code 와 다른 점(의도).** ① 빈 caret 이 낱말 끝에 닿으면 **낱말 시작으로 묻는다**(실측 ② — 그대로 물으면 tsgo 에서만 식별자가 빠진다). ② 서버가 기준보다
넓은 범위를 안 주면 **그 커서에 한해 tree-sitter 로 채운다**(VS Code 는 provider 가 있으면 괄호 provider 도 안 붙여 clangd 주석에서 낱말 → 줄 → 파일로
건너뛴다). ③ **편집도 상태를 버린다**(VS Code 는 커서 이벤트만 들어 caret 을 안 옮기는 편집 뒤에도 옛 사슬로 축소한다). ④ 멀티 커서 합치기는 maru 의
맞닿음 규칙. ⑤ **500 ms 시간 초과**(VS Code 는 끝없이 기다린다). ⑥ 비교 뷰 미지원.

**구현이 계약에 되먹인 것(2026-09-23).** ① **1층의 트리 조회는 구현 전에 반증했다** — 저장소가 한 번도 부르지 않은 `ts_node_parent`·
`ts_node_descendant_for_byte_range` 가 zig·TS·C 에서 사슬을 세우는지 `SYN42` 로 먼저 쟀다(초록). ② 계획 공격 중 「트리는 최신이거나 없다」를
공격하다 **여는 파싱이 끊긴 채 편집이 오면 트리가 틀어지는 기존 결함**이 드러나 #3886 으로 먼저 고쳤다([layering](native-editor-layering.md)
§2.1a 되먹임) — 이 절의 「`pending` 이 아닐 때만」은 그 뒤에도 유지한다(끊긴 동안 트리는 없다). ③ **실서버 캡처(tsgo)**: `this.r` 의 `r` 에서 세 번 →
`this.r * this.r`, 다섯 번 → `Math.PI * (this.r * this.r)`; `lsp.enabled = false` 로 세 번 → 같은 `this.r * this.r`(1층). 파일 계측으로 tsgo 가
13 단 사슬을 주고 세 걸음이 차례로 서는 것을 확인했다. ④ **판정자가 조용히 SKIP 이었다** — 여는 파싱 중 1층을 재는 판정자가 세 줄 문서라 1ns
예산으로도 안 끊겨 건너뛰었다(`SSEL15` — 문서를 늘리고 끊김을 단언한다). ⑤ 변이 전 판정자 대조에서 **못 잡을 갈래 일곱**을 찾아 먼저 세웠다:
낱말 끝 caret 의 물을 자리(`SSEL16`) · utf-16 비ASCII(`SSEL17`) · undo 묶음(`SSEL18`) · caret 드러내기(`SSEL19`) · primary 유지(`SSEL13`) · 사슬·조상
상한(`SSEL20`·`SYN43`) · 비교 뷰의 팔레트 경로(`SSEL21`).

**적대적 검증(2026-09-23, 1~3회차 · 변이 39 + 다시 쓴 6, 판정 `zig build test-editor`).** 변이 전 대조에서 판정자 일곱을 먼저 세웠다(위 ⑤).

| 회차 | 변이 | 결과 |
|---|---|---|
| 0 | 러너 | **무효** — 150 변이 선례처럼 `.zig-cache/o` 가 디스크를 채워 둘째 변이에서 멈췄고, 파일을 비우고 쓰는 되돌리기가 변이 하나를 트리에 남겼다 → `git checkout` 되돌리기 · 여유 25 GB 밑이면 캐시를 비우는 러너로 다시 |
| 1 | 사슬 11 · 해독 4 · rpc 2 · 요청 2 · 상태 15 · 키 1 · 트리 3 | **죽음 27** · 컴파일 거절 6(변이가 변수를 안 쓰게 만들었다 → 2회차에 의미 변이로) · **생존 7** |
| 1 | **D20** 상태 없는 축소가 사슬을 세움 | 판정자 구멍 — 축소가 서버에 묻고 답이 오면 **넓힌다**, 답이 비동기라 선택만 보면 제자리였다 → `SSEL10` 이 「축소는 묻지 않는다」를 단언 |
| 1 | **D21** 시간 초과 500 → 5000 ms | 판정자 구멍 — 판정자가 상수를 읽어 기다렸다 → `SSEL11` 이 계약 값(580 ms 에 선다 · 300 ms 에는 아직)으로 잰다 |
| 1 | A1 기준 포함 거름 · A10 첫 루프 상한 · T3 조상 포함 방어 · D3 `pending` 가드 · D9 합친 뒤 상태 | **등가 다섯**(코드 주석) — 사슬은 앞 단계를 품는 것만 잇는다 · 줄 단계 루프가 같은 상한으로 다시 자른다 · 조상은 늘 품는다 · #3886 뒤로 「`pending` 이면 트리가 없다」 · 「사슬 수 = 커서 수」 대조가 다시 거른다 |
| 2 | D20 · D21 · 다시 쓴 A5·A9·B1·B3·D17·T1 | 죽음 — D20 \`SSEL10\` · D21 \`SSEL11\` · A5 \`SSEL3\` · B1 \`SSEL7\`·\`SSEL11\` · B3 \`SSEL6\`·\`SSEL17\` · D17 \`SSEL13\`. **A9 등가**(공백뿐인 줄 — 줄 단계의 「줄 전체」가 같은 범위를 끼운다). **T1 생존** — 조상 사슬의 같은 범위 거름을 빼도 초록: 픽스처에 부모·자식이 같은 범위인 쌍이 없었다 → \`SYN42\` 에 끝 개행 없는 문서(뿌리 = 선언) — 그 쌍이 있는지 먼저 단언한다 |
| 3 | 기준선 · T1 | 죽음(\`SYN42\`) — **전부 죽거나 등가, 등가 여섯**(A1·A9·A10·T3·D3·D9, 코드 주석) |

**관측점**: `SSEL1~5`·`SSEL20`(순수 사슬: 기준·안쪽부터·교차·줄 단계·낱말 단계·하위 낱말·상한) · `SSEL6~8`(해독·provider·길이 불일치·깊이·utf-16·
id 칸) · `SYN42`·`SYN43`(tree-sitter 조상 사슬·상한) · `SSEL14`(키 표 — 비교 뷰는 컨텍스트가 진다) · `SSEL9~13`·`SSEL15~19`·`SSEL21`(제품 경계 —
키 이벤트 경로: 한 요청·걸음·축소·이동/편집 무효화·1층 여섯 갈래·대기 순 걸음·낡은 답·멀티 커서 합치기·primary·낱말 끝 caret·utf-16·undo 묶음·caret
드러내기·비교 뷰 팔레트). 카운터 `editor_smart_select.{sent, applied, dropped_stale, dropped_error, timeout_fallback, layer1_only}`·
`editor_lsp.{sent_selection_range, received_selection_range}`. 가짜 서버 표식 `SSRNONE`·`SSRSTALL`·`SSRERR`·`SSRSHORT`, `MARU_FAKE_LSP_NOSRCAP=1`.
캡처 훅 `MARU_FORCE_SMART_SELECT=<N>`(서버가 문서를 연 뒤 N 번 — `lsp.enabled = false` 면 1층을 곧바로).

### 8.2r 저장 시 포맷 (2026-10-11, 사용자 결정 — [계획](plans/editor-format-on-save.md))

§8.2e 의 문서 포맷을 사용자의 `⌘S` 앞에 둔다(그 언어에 외부 포매터가 정해지면 언어 서버 대신 그것 — §8.2t). 요청·변환·revision 검증·적용은 §8.2e 그대로이고, 새로 서는 것은 **「응답(또는 시한) 뒤에 저장한다」**
하나다 — 저장은 동기(메인 스레드 쓰기)이고 포맷 응답은 비동기라, 그 사이에 기다림 상태가 하나 선다(`format.State.then_save`).

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **설정** | `editor.format-on-save`(기본 `true`) | 2026-10-11 사용자 결정 — VS Code `editor.formatOnSave` 는 기본 끔, Zed `format_on_save` 는 켬. 서버는 신뢰한 저장소에서만 뜨므로(§8.2a) 신뢰 전 저장소는 늘 곧바로 저장한다 |
| **범위** | 사용자의 `⌘S`(`editor_save`)만. 프로젝트 바꾸기·이름 바꾸기(`WorkspaceEdit`)·충돌 상자의 덮어쓰기는 포맷하지 않는다(덮어쓰기는 이미 포맷된 그 저장의 결말이다). 이름 없는 문서·원격 문서는 서버에 열리지 않아 곧바로 저장한다 | 2026-10-11 사용자 결정 「사용자의 ⌘S만」 — 여러 파일 저장이 파일마다 서버를 기다리고 바꾸기 결과와 포맷 변경이 섞이지 않게(VS Code 도 `applyEdit` 저장은 포맷하지 않는다) |
| **요청** | 설정이 켜져 있고 그 문서의 서버가 ready 이며 `documentFormattingProvider` 를 냈고 문서가 읽기 전용·비교 뷰가 아니면 §8.2e 의 요청을 보내고 **저장을 미룬다**. 아니면 곧바로 저장한다(알림 없음 — 포맷할 수 없는 것은 실패가 아니다) | §8.2e 「서버가 없거나 … 무동작」과 같은 판정(`readyClientFor`) |
| **응답** | §8.2e 대로 적용하고(되돌리기 하나 — 저장 앞의 편집과 따로 되돌린다) **그 뒤에 저장한다**(didSave 는 포맷된 본문으로 — §8.2k). 결과가 버려지면(낡은 revision — 기다리는 사이 타이핑 · 겹침/모양 · 오류 응답) **포맷 없이 지금 본문을 저장한다** — 저장은 포맷 때문에 사라지지 않는다. 알림은 「저장했다」까지 말한다(「포맷하는 사이 문서가 바뀌어 포맷 없이 저장했습니다」·「포맷 결과를 거부해 … 포맷 없이 저장했습니다」 — §8.2e 의 「버렸습니다」만 보면 저장도 안 된 줄 안다). 오류 응답은 결과 없음과 같다(알림 없이 저장) | 2026-10-11 사용자 결정 「시한 뒤 그냥 저장」의 취지 |
| **시한** | 1 초(`format.save_format_timeout_ms`, `awakeMs` 기준). 넘기면 포맷 없이 저장하고 알린다 「언어 서버의 포맷이 늦어 포맷 없이 저장했습니다」. 늦게 온 응답은 seq 가 달라 버려진다. 시한은 언어 서버를 꺼도 잰다(`editor_lsp.pump` 첫머리) | 2026-10-11 사용자 결정. 1 초 — 사람이 저장이 늦다고 느끼기 전이고 정상 서버의 문서 포맷은 대개 그 안에 온다(VS Code 의 옛 `editor.formatOnSaveTimeout` 기본 750ms 와 같은 크기) |
| **기다리는 동안** | 같은 문서의 `⌘S` 는 무동작(시한 안에 끝난다) · `⇧⌥F` 는 자리를 빼앗지 않는다(무동작) · **다른 문서의 `⌘S`** 는 기다리던 문서를 포맷 없이 먼저 저장하고 새 문서의 포맷을 기다린다(자리가 하나다 — 누른 저장을 잃지 않는다) · 기다리던 문서가 닫히면 할 것이 없다(닫기는 저장하지 않은 편집을 묻는다) | 기다림 자리는 §8.2e 와 같은 세션 하나 |
| **늦은 알림** | 응답·시한 뒤의 저장 실패 알림은 §8.2a 의 늦은 응답 규칙대로 `showResponseNotice`(그사이 연 오버레이를 닫지 않는다). 외부 충돌은 그대로 묻는다(C1a) | `LATE5` 와 같은 규율 |
| **응답의 출처** | formatting 응답은 **그 문서를 연 클라이언트가 보낸 것만** 받는다(`format.onClientResponse` — `findDoc`). seq 는 클라이언트(저장소 × 서버)마다 따로 세므로, 다른 저장소의 서버가 늦게 보낸 같은 번호의 응답이 기다리는 문서에 적용될 수 있었다(그 문서의 revision 은 그대로라 검증을 지난다). 남의 응답은 버리지도 적용하지도 않는다 — §8.2e 의 `⇧⌥F` 에도 같다 | 적대적 검증 4회차 — 「다른 문서의 `⌘S`」가 이 길을 쉽게 열었다 |
| **읽기 전용 문서** | 포맷을 묻지 않고 곧바로 저장을 시도해 「읽기 전용 파일이라 저장하지 않았습니다」를 알린다. 예전 `⌘S` 는 이 이유(`ReadOnly`)를 쓰기 오류 집합으로 `@errorCast` 해 **panic** 했다(이 조각의 판정자가 드러냈다) | §3.9d 「저장 실패는 이유별로 말한다」 |
| **선택 없는 문서** | 열고 caret 을 한 번도 놓지 않은 문서(선택이 null)도 포맷한다 — 맨 앞을 임시 caret 으로 적용하고 다시 null 로 둔다(`applyEditAsOneWithUndo`). 예전 `applyEditAsOne` 은 선택이 없으면 조용히 실패해 「열고 바로 `⇧⌥F`」도 포맷되지 않았다(이 조각의 판정자가 드러냈다) | §3.6 「실패하면 문서가 그대로다」는 실패를 말해야 한다 |
| **하지 않는 것** | 타이핑 시 포맷 · 언어별 켜고 끄기 · 시한 설정 키 · 모두 저장(없다) · `willSaveWaitUntil` | 다음 |

**관측점**: `FOS1`(제품 경계: 가짜 서버 — `⌘S` 가 요청 하나를 보내고 응답 전엔 디스크가 그대로, 응답 뒤 두 줄이 되돌리기 하나로 바뀌고 저장·didSave;
기다리는 동안 같은 문서의 `⌘S`·`⇧⌥F` 무동작; 설정 끔·포맷 못 하는 서버는 곧바로 저장; 낡은 revision·겹침은 알리고 포맷 없이 저장; `FMTSTALL`
(가짜가 답하지 않는다)은 시한 전엔 기다리고 시한 뒤 포맷 없이 저장·알림(시한은 구조 필드로 당긴다); 다른 문서의 `⌘S` 는 기다리던 것을 먼저 저장) ·
`FOS2`(소스 판정 — lsp.zig 는 formatting 응답을 `onClientResponse` 로만 넘긴다) · `LATE5`(응답 함수의 알림 자리 — 그대로) · `FMT1`·`FMT2`(§8.2e 그대로).
FOS1 의 그 밖: 읽기 전용 문서는 요청 없이 그 자리에서 알림 · 그 문서를 열지 않은 클라이언트의 같은 번호 응답은 기다림을 그대로 둔다 · 응답 뒤의 저장 실패(파일이 지워짐)는 그사이 연 팔레트를 닫지 않고 알림을 미룬다 · 언어 서버를 꺼도 시한이 저장한다.

### 8.2s 저장 시 code action (2026-10-11, 사용자 결정 — [계획](plans/editor-code-actions-on-save.md))

§8.2h 의 code action 을 사용자의 `⌘S` 앞에 둔다(§8.2r 의 저장 시 포맷보다 먼저 — VS Code `editor.codeActionsOnSave` 와 같은 순서). 요청·항목
파싱·resolve 는 §8.2h, 적용 규칙(정렬·겹침 거부·되돌리기 하나·선택 없는 문서)은 §8.2e·§8.2r 그대로이고, 새로 서는 것은 **kind 를 하나씩 묻는
단계**(`save_actions.State`)와 **그 문서만 고친다**는 규칙이다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **설정** | `editor.code-actions-on-save` — 쉼표로 가른 LSP `CodeActionKind` 목록(`source.organizeImports, source.fixAll`), **기본 빈 값(끔)**. 세팅 화면의 텍스트 행(빈 값을 받는다 — 끄기) | 2026-10-11 사용자 결정 — VS Code `editor.codeActionsOnSave`·Zed `code_actions_on_format` 도 기본 빈 값이고 kind 이름으로 켠다. import 정리·fixAll 은 코드의 뜻을 바꿀 수 있어(쓰지 않는 import 삭제의 부수 효과) 사용자가 켠다 |
| **범위** | 사용자의 `⌘S` 만(§8.2r 과 같다). 그 문서를 연 준비된 서버 중 `codeActionProvider` 를 낸 것이 하나라도 있고(주·보조 — §8.2u) 문서가 읽기 전용·비교 뷰가 아닐 때. 아니면 곧바로 포맷 단계(§8.2r) | §8.2r |
| **요청** | 설정의 kind 를 **적힌 순서대로 하나씩**, 그 kind 마다 **그 kind 를 알린 서버**(`codeActionKinds` 가 위계 양쪽으로 덮는 것 — `source.fixAll` 은 `source.fixAll.ruff` 를 덮고 그 반대도; 목록을 알리지 않았으면 무엇이든; VS Code 도 `providedCodeActionKinds` 로 provider 를 거른다)에 **주 서버 먼저 차례로**: `textDocument/codeAction{range: 문서 전체, context{diagnostics: 그 서버의 진단 전부, only: [그 kind], triggerKind: 2}}`(id 는 §8.2h 칸 — 같은 seq 카운터라 메뉴와 겹치지 않는다). 하나를 적용하면 revision 이 올라 다음 서버·다음 kind 의 요청이 새 본문을 본다. 서버마다 시한이 따로다 | VS Code 도 kind 마다 따로 묻는다(앞 적용이 뒤의 범위를 바꾼다). `Automatic` — 사용자가 고른 것이 아니다 |
| **항목** | §8.2h 의 파싱(edit 이 있거나 resolve 할 수 있는 `CodeAction`, `isPreferred` 가 앞) 뒤 **kind 가 그 kind 와 같거나 그 아래 계층**(`source.fixAll.eslint` 는 `source.fixAll` 에 든다; 점 경계)인 **첫 항목 하나**. kind 가 없거나 다른 항목(`only` 를 무시한 서버의 quickfix)은 거른다. `edit` 이 없으면 `codeAction/resolve`(§8.2h). `command` 는 실행하지 않는다 | LSP 3.17 `CodeActionKind` 계층 · §8.2 seam |
| **적용** | **그 문서만**: `WorkspaceEdit` 이 다른 파일·파일 연산을 건드리면 그 항목을 건너뛰고 알린다 「다른 파일도 고치는 저장 시 코드 액션(‹kind›)을 건너뛰었습니다」(이 문서도 고치지 않는다). 겹침·모양 오류는 거부하고 알린다. 적용은 kind 마다 되돌리기 하나(`applyEditAsOneWithUndo` — 선택 없는 문서도) | 2026-10-11 사용자 결정 「그 문서만 — 아니면 건너뜀」 — `⌘S` 하나가 화면에 없는 파일을 디스크에 쓰지 않는다 |
| **시한·낡음** | 요청마다 1 초(`format.save_format_timeout_ms` 와 같은 값). 넘기면 남은 kind 를 건너뛰고 알린 뒤(「저장 시 코드 액션이 늦어 건너뛰고 저장했습니다」) 포맷·저장으로. 응답 전에 문서가 바뀌었으면 남은 kind 를 건너뛰고 알린 뒤 포맷·저장 — 저장은 code action 때문에 사라지지 않는다. 시한은 언어 서버를 꺼도 잰다 | §8.2r 과 같은 규율 |
| **기다리는 동안** | 이 저장은 **누른 순간의 kind 목록 사본**을 끝까지 돈다(기다리는 사이 Reload Config 가 설정을 바꿔도 — 적대적 검증 2회차) · 읽기 전용 문서는 묻지 않고 곧바로 「읽기 전용」 알림 · 같은 문서의 `⌘S` 무동작 · 다른 문서의 `⌘S` 는 기다리던 문서의 남은 kind 를 건너뛰고 포맷·저장으로 먼저 보낸다 · 응답은 지금 묻는 서버의 것만 받는다(그 이름과 seq 가 맞아야 — 아니면 메뉴 §8.2h 로 넘긴다, §8.2r 「응답의 출처」) | §8.2r |
| **하지 않는 것** | 한 kind 의 항목 여럿 적용(첫 것만) · 언어별 목록 · `source` 밖 kind 의 경고 · 여러 파일 적용 · `command` 실행 · 시한 설정 키 | 다음 |

**관측점**: `CAK1`(순수: 설정 목록 가르기·kind 계층 판정 — 점 경계·위 계층·빈 값) · `LSJ11`(순수: 저장 시 요청 — 같은 id 칸·`only`·`triggerKind: 2`) ·
`CSA1`(제품 경계: 가짜 서버의 `only` 응답 — kind 둘을 하나씩 묻고 적용(하위 kind 포함)·되돌리기 kind 마다 하나·다 돈 뒤 저장; 같은 문서의 `⌘S` 무동작;
요청과 다른 kind 거름; resolve; 다른 파일 → 건너뜀·알림; 겹침 → 거부·알림; `CASTALL` 시한(구조 필드로 당긴다); 낡은 revision; 빈 설정은 곧바로 저장;
code action 이 포맷보다 먼저(포맷 요청은 그 뒤); 남의 클라이언트 응답은 받지 않음; 기다리는 사이 설정이 바뀌어도 누른 순간의 목록; 읽기 전용은 요청 없이 알림).

### 8.2t 외부 포매터 (2026-10-12, 사용자 결정 — [계획](plans/editor-external-formatter.md))

§8.2e(`⇧⌥F`)·§8.2r(`⌘S`)의 포맷을 언어 서버 말고 **저장소가 고른 외부 포매터**로도 한다. Prettier 를 쓰는 저장소에서 TS 서버의 내장 포매터가 다른 스타일로 바꾸던 것, pyright 에 포맷이 없어 Python 이 포맷되지 않던 것, zls 가 없으면 Zig 포맷이 없던 것을 막는다. 실행은 §8.1 의 도구 실행 규칙을 따르고, 적용 규칙(되돌리기 하나·선택 없는 문서)은 §8.2e·§8.2r 그대로다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **설정** | `editor.formatter.<언어>`(언어는 편집기 문법 이름 — `typescript`·`tsx`·`javascript`·`json`·`css`·`html`·`markdown`·`python`·`rust`·`zig`·`go` …) = `auto`(기본)·`lsp`·`off`·`prettier`·`biome`·`oxfmt`·`ruff`·`black`·`rustfmt`·`zig-fmt`·`command: ‹argv›`. 모르는 언어·값·빈 명령은 진단 뒤 무시 | 2026-10-12 사용자 결정 「저장소 설정 감지 + 설정으로 덮기」 |
| **감지(`auto`) — JS 계열** | 그 문법을 다루는 도구(Prettier·oxfmt: JS·TS·TSX·JSON·CSS·HTML·Markdown, Biome: JS·TS·TSX·JSON·CSS)마다 문서 폴더부터 저장소 루트까지 가장 가까운 설정을 찾는다 — Prettier `.prettierrc`·`.prettierrc.{json,json5,yaml,yml,toml,js,cjs,mjs,ts,cts,mts}`·`prettier.config.{js,cjs,mjs,ts,cts,mts}`·`package.json` 의 최상위 `"prettier"` 키(의존성은 설정이 아니다), Biome `biome.json`·`biome.jsonc`, oxfmt `.oxfmtrc.json`·`.oxfmtrc.jsonc`. 하나면 그것, **둘 이상이면 고르지 않고** 「‹도구들› 설정이 함께 있습니다 — `editor.formatter.<언어>` 로 고르세요」(`⇧⌥F` 는 누를 때마다, `⌘S` 는 그 문서에서 한 번 — 포맷 없이 저장), 없으면 언어 서버 | 2026-10-12 사용자 결정(EF2 — 권장안 「가장 가까운 것」 대신 「여럿이면 알림」). 도구별 다루는 문법은 각 공식 언어 지원표(Biome 의 HTML 은 따로 켜야 해 뺐다) |
| **감지(`auto`) — Python** | 문서 폴더부터 루트까지 Python 설정(`pyproject.toml`·`ruff.toml`·`.ruff.toml`)이 있는 가장 가까운 폴더에서 ruff 의 포맷 표(`[tool.ruff.format]`·ruff.toml 의 `[format]`)면 ruff, 아니면 `[tool.black]` 이면 black, 그것도 없고 ruff 설정만 있으면 ruff. TOML 해석기 없이 표 머리 줄만 본다 | 2026-10-12 사용자 결정 「포맷 설정이 있는 쪽」 — ruff 를 린터로만 쓰는 black 저장소를 따른다 |
| **감지(`auto`) — Rust·Zig** | 그 문서의 언어 서버가 지금 포맷할 수 있으면(준비된 클라이언트·`documentFormattingProvider` — `canFormat`) 언어 서버(rust-analyzer·zls 도 같은 도구를 부른다), 아니면 rustfmt·zig fmt 를 직접 | 2026-10-12 사용자 결정 「언어 서버가 포맷 못 할 때만」 |
| **실행 파일** | Prettier·Biome·oxfmt 는 가장 가까운 `node_modules/.bin`, ruff·black 은 가장 가까운 `.venv/bin`·`venv/bin`, 없으면(rustfmt·zig 는 처음부터) 그 저장소 도구 환경(§8.1)의 PATH(절대 경로 항목만). 사용자 명령은 첫 낱말 — 절대 경로면 그것, 아니면 PATH(상대 경로는 받지 않는다). 감지한 도구의 실행 파일이 없으면 **포맷하지 않고** 알린다(언어 서버로 물러서면 다른 스타일로 바꾼다) | 2026-10-12 사용자 결정 「저장소 안 먼저, 없으면 PATH」 |
| **실행** | 셸 없이 `macos_spawn.spawnGrouped`, cwd 는 열린 저장소 루트 FD, 환경은 언어 서버와 같은 도구 환경(사용자 셸 환경·제외 목록·저장소 셸 환경), 제 프로세스 그룹. 문서 본문(BOM 을 뗀 것, CRLF 그대로)을 stdin 으로 넣고 stdout 을 받는다. argv: Prettier·oxfmt `--stdin-filepath <경로>`, Biome `format --stdin-file-path=<경로>`, ruff `format --stdin-filename <경로> -`, black `-q --stdin-filename <경로> -`, rustfmt `--emit stdout --edition <가장 가까운 Cargo.toml 의 [package] edition>`(없으면 빼고 — rustfmt 의 기본 2015 는 `async fn` 을 깨뜨린다), zig `fmt --stdin`, 사용자 명령은 공백으로 가르고 큰따옴표로 묶은 낱말(이스케이프 없음)에서 `{path}` 를 문서 경로로(낱말 안에서도). 시한 3 초(Node 첫 실행이 1 초를 넘는다), stdout 16 MiB, stderr 64 KiB(앞부분만) — 넘으면 그룹째 끝낸다. 작업 스레드가 실행하고 메인은 tick 에서 결과를 가져간다. 사용자 명령을 못 읽으면(닫히지 않은 따옴표) 실행하지 않고 알린다 | §8.1 「shell 없이 argv·cwd=root·timeout·byte 상한·process-group·reap」, 각 도구의 공식 CLI(실측 — 계획) |
| **신뢰** | **신뢰한 저장소에서만** 실행한다(실행 파일이 PATH 의 것이어도 — Prettier 는 저장소의 설정 JS·플러그인을 실행한다). 신뢰 전·거부면 `⌘S` 는 포맷 없이 곧바로 저장하고(시트를 띄우지 않는다), `⇧⌥F` 는 결정이 없으면 저장소 신뢰 시트를, 묻지 않는 root 면 이유를 알린다 | §8.1 「저장소 단위 신뢰 하나 — 포매터도 덮는다」 |
| **결과 적용** | 종료 코드 0 의 stdout 을 지금 본문과 **줄 대응(`diff.hunks`)의 덩어리마다 편집 하나**로(덩어리 안은 같은 머리·꼬리를 뗀다) — 덩어리 사이의 커서는 제자리다. 되돌리기 하나(`applyEditAsOneWithUndo`). 같으면 무변경. 띄운 뒤 문서가 바뀌었으면 버린다 — 낡음은 **편집기의 본문 revision**(`opened.file.revision`)으로 잰다(`lsp_version` 은 언어 서버가 그 문서를 열 때 오른다). **빈 stdout 은 받지 않는다**(본문을 통째로 지운다). 0 이 아니면 stderr 에서 이유 한 줄(`×` 로 시작하는 진단 줄이 있으면 그것, 아니면 첫 줄 — `[error]` 머리와 그 줄 안의 문서 경로는 뗀다)을 알린다 | §8.2e·§3.6 |
| **저장 시** | `⌘S` 는 저장 시 code action(§8.2s — 언어 서버) 다음 포맷 단계에서 외부 포매터를 띄우고 결과(또는 실패·시한·낡음) 뒤에 저장한다. 실패·시한·낡음은 「…포맷 없이 저장했습니다」를 알린다. 사용자 셸 환경을 아직 담는 중이면 저장을 미루고 기다렸다가 띄운다(Prettier 는 PATH 의 `node` 가 필요하다). 저장 시한은 실행기 시한 + 1 초 | §8.2r 「저장은 포맷 때문에 막히지 않는다」 |
| **보이기** | 팔레트 「Editor: Show Formatter Info」 — 지금 문서의 포매터와 그 이유(감지한 설정 파일·`editor.formatter` 설정·언어 서버가 포맷할 수 없어 직접), 저장소와 신뢰, 실행 파일(저장소 안인지). 앱 로그 `format` 범위에 실행마다 한 줄(실행 파일·설정)과 결과 한 줄(종료 코드·걸린 시간·바이트) | §8.1 「해결된 executable·config discovery 를 사용자·trace 에」 |
| **하지 않는 것** | 범위 포맷 · 원격(SSH)·이름 없는 문서(`auto` 는 언어 서버로, 포매터를 적었으면 알림) · 세팅 화면의 행(설정 파일에서) · 린트 수정(ESLint·ruff 의 fix 는 보조 언어 서버 §8.2u 가 맡는다; clippy 의 `--fix` 는 크레이트 전체를 고쳐 「그 문서만」에 맞지 않는다) · OS 샌드박스(§8.1) | [계획](plans/editor-external-formatter.md) |

**관측점**: `EXF1~8`(순수: 설정과 계획(적어 둔 포매터·JS 하나/여럿·Python·Rust·Zig 의 언어 서버 여부)·JS 감지(가장 가까운 설정·`package.json` 키·도구별 문법·루트 밖은 안 봄)·실행 파일 폴더·덩어리 편집(커서·CRLF·끝 개행)·설정 언어 칸 = 편집기 문법·설정 값 철자(`zig-fmt`·`command:`)·로더의 forgiving·Python 감지(포맷 표·black·ruff 만·가장 가까운 폴더·TOML 머리 줄)·Cargo edition·도구별 argv·사용자 명령의 따옴표·`{path}`) · `DFH1`(순수: 줄 대응의 덩어리) · `EFP1·EFP2`(실행기: 1 MiB stdin, 0 이 아닌 종료와 stderr, 실행 파일 없음은 `spawn_failed`, cwd·환경은 준 것, 닫힌 stdin 에 SIGPIPE 없음, 시한에 손자까지 그룹째 끝냄, stdout 상한, stderr 앞부분, 버린 id) · `EXFL1`(실패 이유 줄: Prettier·Biome·black 의 실제 모양) · `EXFB1`(제품 경로: Prettier — `⌘S`·`⇧⌥F`·인자·cwd·덩어리 둘·커서·정보 명령·막 연 문서의 결과를 버리지 않음·`lsp`·`off`·실패·빈 출력·시한·낡음·실행 파일 없음·설정이 없으면 언어 서버) · `EXFB2`(셸 환경을 읽는 중엔 기다렸다가 띄움·그사이 시한이면 포매터 이름으로 알림·자식은 담은 도구 환경·창을 닫으면 결과를 버림·신뢰 전 `⌘S` 는 곧바로 저장·`⇧⌥F` 는 시트) · `EXFB3`(EF2: JS 도구 둘이면 알림(⌘S 는 문서마다 한 번)·설정으로 Biome·`.venv` 의 ruff·언어 서버가 못 하면 zig fmt·rustfmt 의 Cargo edition·정보 명령의 이유·사용자 명령의 `{path}`·못 읽는 명령).

### 8.2u 보조 언어 서버 (2026-10-13, 사용자 결정 — [계획](plans/editor-auxiliary-servers.md))

한 문서에 **주 서버(§8.2a 「서버 찾기」) 말고 린트 서버를 함께** 붙인다 — pyright 에 없는 ruff 의 린트 진단과 fix, TS 서버에 없는 ESLint 처럼. 보조 서버는 진단과 code
action(`⌘.` 메뉴·저장 시)만 맡고, 그 밖의 기능(호버·완성·이름 바꾸기·정의·포맷)은 지금처럼 주 서버만 한다. 수명·신뢰·동기화·재시작은 §8.2a 의
클라이언트 그대로다.

| 축 | 결정 | 근거 |
| --- | --- | --- |
| **표** | 문법 → 보조 서버(`session/lsp/auxiliary.zig`): python → `ruff server` · javascript·typescript·tsx → `vscode-eslint-language-server --stdio`(설치 `npm i -g vscode-langservers-extracted` — 실행 파일은 그 서버, 검사는 저장소의 `eslint` 라이브러리가 한다)·`biome lsp-proxy`·`oxlint --lsp`(그 순서 — `⌘.` 메뉴를 합치고 저장 시 묻는 순서) · json·css → `biome lsp-proxy`(주 서버 표가 없어 보조 서버만 뜬다; CSS 는 **`.css` 파일만** — 문법 css 가 덮는 `scss`·`less` 는 Biome 이 다루지 않는다: languageId 를 그 값으로 보내면 진단이 없고 `css` 로 보내면 거짓 구문 오류, 2026-10-13 실측). 설정을 찾은 것은 **전부** 뜬다(한 문서에 셋까지 — 옮기는 중인 저장소는 ESLint 와 oxlint 를 함께 쓴다). 주 서버 표와 실행 파일 이름이 겹치지 않는다(겹치면 `(root, 실행 파일)` 열쇠가 두 역할을 한 클라이언트로 합친다) | 2026-10-13 사용자 결정 「ESLint + ruff, Biome·oxlint 는 같은 틀에 다음 조각으로」 |
| **띄우는 조건** | **저장소 설정이 있을 때만** — 문서 폴더부터 저장소 루트까지 그 도구의 설정을 찾는다: ruff 는 `ruff.toml`·`.ruff.toml`, 또는 `pyproject.toml` 의 `[tool.ruff]`·`[tool.ruff.<무엇>]` 표 머리(TOML 해석기 없이 줄 단위 — 외부 포매터 §8.2t 와 같은 함수). ESLint 는 `eslint.config.{js,mjs,cjs,ts,mts,cts}`·`.eslintrc`·`.eslintrc.{js,cjs,json,yaml,yml}`, 또는 `package.json` 의 최상위 `eslintConfig`(의존성은 설정이 아니다). Biome 은 `biome.json`·`biome.jsonc`(외부 포매터 §8.2t 의 목록 그대로). oxlint 는 `.oxlintrc.json`·`.oxlintrc.jsonc`·`oxlint.config.ts`·`oxlint.config.mts`(oxlint 1.87 이 찾는 목록). 감지는 문서마다 처음 동기화할 때 한 번이다(root 를 다시 풀면 다시 본다). 주 서버가 없어도(설치 안 됨·주 서버 표가 없는 JSON·CSS) 뜬다 | 2026-10-13 사용자 결정 「저장소 설정이 있을 때만」 — 설정 없는 저장소엔 아무 일도 없다 |
| **실행 파일** | 그 클라이언트를 세운 문서의 폴더부터 루트까지 가장 가까운 저장소 폴더(ruff 는 `.venv/bin`·`venv/bin`, ESLint·Biome·oxlint 는 `node_modules/.bin` — 외부 포매터와 같은 `findLocalBinIn`), 없으면 그 환경의 PATH(§8.2a 와 같이). 찾지 못하면 「없음」으로 조용히 선다 — 상태바는 주 서버 하나다 | 2026-10-13 사용자 결정 「저장소 먼저, 그다음 PATH」 |
| **신뢰** | 저장소 단위 그대로(§8.2a) — 한 시트가 그 저장소의 서버 전부를 덮는다. 주 서버가 먼저 묻는다(같은 문서에서 주 서버를 먼저 붙인다). 보조 서버가 있는 문법엔 늘 주 서버도 있다(LS1 부터 — JSON·CSS 도; 판정자 `AUX6`) — 팔레트 「이 저장소 신뢰 철회·잊기」는 주 서버의 클라이언트로 저장소의 결정을 찾는다(주 서버가 없는 문서면 「언어 서버를 쓰는 편집기 문서에서 쓸 수 있습니다」) | §8.1 「저장소 단위 신뢰 하나」 |
| **보내는 것** | 문서 동기화(`didOpen`·`didChange`·`didClose`)와 code action(`textDocument/codeAction`·`codeAction/resolve` — §8.2h 의 「서버가 여럿이면」·§8.2s 의 kind 를 알린 서버), pull 진단 서버엔 `textDocument/diagnostic` 뿐. 언어별 설정 블롭(§8.2n 「서버 설정」)은 주 서버에만. 보조 클라이언트가 보낸 응답 중 `initialize`·`shutdown`·code action·pull 진단 밖의 것은 **청하지 않은 것**이라 버린다 — 요청 번호(seq)는 클라이언트마다 따로 세므로, 그대로 받으면 번호가 같은 주 서버의 hover·완성 대기를 보조 서버의 응답이 채운다 | 2026-10-13 사용자 결정 「진단 + code action」 |
| **pull 진단** | ESLint 는 **pull 만** 낸다(`diagnosticProvider` — push 를 40 초 기다려도 오지 않는다, 2026-10-13 실측). **TS 7 네이티브(`tsgo`·TS 7 의 `tsc --lsp`)도 파일 진단은 pull 로만** 낸다 — push 는 tsconfig 자체의 진단뿐이다(2026-10-21 실측: 2026-01~07 판 전부, typescript-go 소스로도 확인; [계획](plans/editor-lsp-servers-expand.md) LS2 — 그 전엔 주 서버에 pull 을 알리지 않아 tsgo 사용자에게 TS 오류가 하나도 서지 않았다. 가짜 서버가 push 를 내서 판정자가 못 봤다). 서버 표가 그렇다고 적은 서버(`Server.pull_diagnostics` — 보조 서버 ESLint, 주 서버 tsgo·`tsc`·`ruby-lsp`(LS4 — ruby-lsp 도 pull 만 낸다)·`rust-analyzer`(push 누락 복구))의 `initialize` 에만 `textDocument.diagnostic` 을 알리고(그 칸이 꺼진 서버엔 알리지 않는다 — push 로 내는 서버가 pull 로 바꾸면 지금 동작이 바뀐다; sourcekit-lsp 는 pull 을 알리면 pull, 안 알리면 push 로 낸다(실측) — 칸이 꺼져 push 다; 주 서버의 pull 결과는 주 서버 칸 `lsp` 에 선다), 서버가 `diagnosticProvider` 를 냈으면 그 문서를 보낸 뒤마다(didOpen·didChange) `textDocument/diagnostic`(id 칸 `20e8` — i32 안의 마지막 칸)을 묻는다 — 서버 표가 장벽을 적은 서버(`Server.pull_barrier` — ruby-lsp, LS4)엔 **장벽을 먼저 친다**: 장벽 요청(위치 없는 `textDocument/selectionRange` — 답은 빈 배열, pull 과 같은 id 칸)의 답(오류여도)이 온 뒤에 묻고, 기다리는 사이 다시 보내면 그 답에 묻지 않고 장벽을 다시 친다. ruby-lsp 는 요청을 읽기 스레드가 **그때 적용돼 있는 본문**으로 곧 파싱하고 didChange 는 작업 스레드가 받은 순서대로 나중에 적용해, 작업 스레드가 앞의 요청(타이핑마다의 완성·RuboCop)에 붙잡혀 있으면 pull 이 옛 본문의 진단을 계산해 다음 편집까지 캐시한다 — 시간을 띄우는 것으로는 못 막았다(30 ms 를 띄워도 타이핑 중 났다, 실측). 받은 순서대로이므로 didChange 뒤에 보낸 요청의 답이 왔으면 그 didChange 는 적용됐다. 다른 pull 서버(tsgo·ESLint·rust-analyzer)는 didChange 를 먼저 적용해 곧바로 묻는다. 그 `diagnosticProvider` 가 `interFileDependencies: true` 면(tsgo·rust-analyzer) **그 클라이언트의 다른 열린 문서도** 다시 묻는다 — 한 파일의 타입이 다른 파일의 오류를 바꾼다(push 서버라면 서버가 스스로 다시 게시하던 일이다). 문서를 닫을 때는 다시 묻지 않는다. 문서마다 하나만 기다린다 — 그 사이 다시 보내면 답을 버리고 다시 묻는다. 답이 왔을 때 본문이 서버가 본 version 이 아니면(아직 보내지 않은 편집) 버리기만 한다 — 그 편집을 보낼 때 묻는다. `full` 은 그 서버의 칸을 갈아 끼우고 `unchanged` 는 둔다. 서버의 `workspace/diagnostic/refresh` 에는 `null` 로 답하고 그 서버의 문서를 다시 묻는다(장벽 서버면 장벽부터; 그래서 pull 서버의 `initialize` 엔 `workspace.diagnostics.refreshSupport` 도 알린다 — tsgo 는 알린 클라이언트에만 보낸다: 디스크의 파일이 바뀌면(다른 파일 저장·checkout·설치) 보낸다, 실측. 안 알리면 열린 문서의 「모듈 없음」이 그 문서를 고칠 때까지 남는다) | LSP 3.17 pull 진단 |
| **설정 답** | §8.2a 는 서버 요청을 전부 거부한다 — 예외로 **고정 설정이 있는 보조 서버(ESLint)의 `workspace/configuration` 에 그 설정으로 답한다**(그 클라이언트의 `initialize` 에 `workspace.configuration: true`). 요청의 `items` 수만큼 같은 객체: `validate: on`·`run: onType`·`workingDirectory: {mode: auto}`·`workspaceFolder`(저장소 루트)·`experimental: {}`(없으면 서버가 `useFlatConfig` 를 못 읽어 진단 요청이 실패한다 — 실측; `useFlatConfig` 는 두지 않는다, 서버가 ESLint 판에 맞춰 알아본다)·`codeActionOnSave.enable: false`(저장 시 고치기는 §8.2s 의 kind 로)·`format: false`(포맷은 §8.2t). 읽기 요청이고 답은 우리 상수라 승인 UI 가 필요한 「행동」이 아니다. 그 밖의 서버·그 밖의 요청(`client/registerCapability` 등)은 지금처럼 거부한다 — Biome(`section: biome`)·oxlint(`section: oxc_language_server`)도 설정을 묻지만 거부해도 진단·fix 가 돈다(2026-10-13 실측). 서버의 fix 는 그대로 적용한다 — Biome 의 `source.fixAll.biome` 은 고친 뒤 포맷까지 한 본문이다(실측) | ESLint 서버는 설정 객체가 없으면 검사하지 않는다(`null` 이면 `workingDirectory` 를 못 읽어 실패 — 실측) |
| **진단** | 문서의 서버 진단은 **서버마다 칸이 따로**다(주 서버 `lsp`, 보조 서버는 실행 파일 이름의 칸 — 한 문법의 보조 서버 수까지). `publishDiagnostics` 는 그 서버의 칸만 갈아 끼우고, 서버를 내릴 때도 그 칸만 걷는다. 합친 목록(§5.4)은 서버 칸 전부 + 구문 오류. 호버의 `출처(코드)`(§8.2b)는 그 진단을 낸 서버 이름이다. 진단의 `data`(LSP 3.16 — JSON 원문)와 `source` 문자열은 들어 그 서버의 code action 문맥에 되돌린다(ruff 는 `source` 가 `Ruff` 인 문맥 진단에만 줄 단위 fix 를 낸다) | 한 칸이면 두 번째 서버의 publish 가 첫 서버의 진단을 지운다 |
| **보이기** | 「Language Server: Show Server Info」에 보조 서버마다 한 줄 — 「보조 서버 ‹상태› — 설정 ‹루트 기준 경로› · ‹실행 파일›」(실행 파일을 못 찾으면 그렇게 말한다). 주 서버의 저장소·경로 줄보다 앞이다(알림은 6 행에서 끝부터 잘린다 — 보조 서버가 셋이면 주 서버의 설정·경로 줄이 밀려난다). 주 서버가 없는 문서(`.zsh` 처럼)엔 보조 서버도 없어 「언어 서버를 쓰는 편집기 문서에서 쓸 수 있습니다」다. 상태바는 주 서버 하나다 | §8.1 「해결된 executable·config discovery 를 사용자에게」 |
| **프로세스** | 그룹째 내리는 것은 §8.2a 그대로다. Biome 의 프록시는 데몬(`biome __run_server --stop-on-disconnect`)을 **제 프로세스 그룹**으로 띄워 우리 그룹 종료가 닿지 않는다 — 마지막 프록시가 끊기면 데몬이 스스로 내려간다(`initialize` 뒤 그룹 SIGTERM → 곧 사라짐, 2026-10-13 실측). `initialize` 전에 죽인 프록시의 데몬은 남았다가 다음 Biome 세션이 끊길 때 함께 내려간다 | Biome 의 구조(사용자 단위 데몬 하나를 프록시들이 나눠 쓴다) |
| **하지 않는 것** | `command` 만 있는 code action(§8.2h ⑤ — ESLint 의 줄 단위 quickfix·「이 줄 끄기」·`⌘.` 의 「모두 고치기」는 전부 `eslint.apply*` 명령이라 메뉴에 안 뜬다; 저장 시 `source.fixAll.eslint` 는 edit 이라 된다) · 주 서버가 없는 문서의 상태바 항목(정보 명령으로 본다) · Biome 의 SCSS·Less·GraphQL·HTML · 보조 서버의 호버·완성·포맷 · 설정 파일을 나중에 만든 문서의 다시 감지(다시 열어야 한다) · 한 저장소의 `.venv` 여럿(처음 세운 문서의 것을 쓴다) | [계획](plans/editor-auxiliary-servers.md) |

**Rust 진단 복구(2026-10-26).** rust-analyzer는 캐시 예열/GC의 snapshot 취소 뒤 push를 다시 발행하지 않는 경우가 있어 pull로 조회한다.
서버가 pull provider를 알리면 그 서버의 파일 진단은 pull만 적용해 늦은 push가 덮지 못하게 한다. provider가 없으면 push를 유지한다.
현재 문서 version과 요청 seq를 검증하며, `ServerCancelled(-32802)`의 `data.retriggerRequest=true`에만 자동 재요청한다.
L2의 `lsp_requests.DiagnosticRetry`가 120ms부터 최대 2초까지 backoff하고 편집·refresh·정상 응답·재시작·문서 퇴역은 예약을 비운다.
영구 오류·재요청 금지·잘못된 취소 data는 반복하지 않는다. 요청 준비/큐 전송/진단 적용의 할당 실패도 backoff 뒤 다시 묻는다.
진단은 L2에서 새 목록과 메시지 저장소를 먼저 준비한 뒤 빌린 뷰 캐시를 비우고 교체한다.
캐시는 곧바로 다시 합치며 합치기 할당 실패는 dirty를 유지해 다음 프레임에 재시도한다. push도 같은 원자적 게시를 사용하되,
push-only 서버의 할당 실패에 지원하지 않는 pull을 보내지는 않는다. 재현은 [Rust 진단 조사](../tools/editor-lsp-real/rust-diagnostics.md),
검증은 `test-editor-rust-pull`이 소유한다. 실행·저장·신뢰 정책은 그대로다.

**관측점**: `AUX1·AUX2`(순수: 보조 서버 표·주 서버 표와 이름이 안 겹침·ruff 감지 — 가장 가까운 설정·`[tool.ruff.lint]`·다른 표만이면 아님·루트 밖은 안 봄) · `ASB1`(제품 경로: 설정 없는 문서엔 안 뜸 · 설정 있는 문서에 주 서버와 함께 저장소 `.venv/bin/ruff` 가 `server` 로 뜸 · 두 서버의 진단이 각자 칸에 · 진단의 서버 이름 · 정보 명령 줄 · 한 서버의 빈 목록이 다른 칸을 안 지움 · 보조 서버의 청하지 않은 hover 응답(같은 번호)을 버림 · 호버 출처 줄이 ` ruff(A1)`) · `ASB2`(제품 경로: 저장소 밖 문서의 root 를 다시 풀면 — 상위 폴더 `git init` 뒤 상태바 — 감지도 새 root 범위로) · `CAK3`(순수: 서버가 알린 kind 사본·위계 양쪽 덮기·목록 없음/넘침은 무엇이든) · `CAK4`(순수: 문맥 진단의 `data` 원문·`source` 왕복·없으면 안 실음) · `LSP3` 보강(진단 `data`·`source` 도 메시지 저장소에 먼저 잡는다 — 재할당 없이) · `AUX3`(순수: ESLint 감지 — flat·옛 설정·`package.json` 의 `eslintConfig`·의존성은 아님·루트 밖) · `AUX4`(순수: ESLint 의 고정 설정 — `experimental`·`options` 는 객체·`rulesCustomizations` 는 배열·저장 시 고치기와 포맷은 끔) · `LSJ22`(순수: pull 요청 `20e8` 칸·classify·`full`/`unchanged`·provider·능력은 고른 클라이언트에만·설정 응답은 items 수만큼) · `LSS1`(순수: 문서의 languageId 는 그 문법의 값) · `ASB4`(제품 경로, ESLint 꼴 가짜 서버: 저장소 `node_modules/.bin` 에서 떠 설정에 답하고 pull 로 진단·편집 뒤 다시 묻기·빈 목록·refresh·같은 클라이언트의 `.tsx` 는 `typescriptreact`·`⌘.` 와 저장 시 `source.fixAll.eslint`·죽었다 다시 뜨면 다시 묻기·지난 version 의 답은 버림) · `ASB5`(제품 경로: provider 를 안 내는 서버엔 pull 을 묻지 않는다) · `ASB3`(제품 경로: `⌘.` 가 두 서버에 각자의 진단·`data`·`source` 로 물어 주 서버 먼저 합침·보조 항목 적용 · 늦은 보조 서버는 첫 답 뒤 시한까지만 · 저장 시 `source.fixAll` 은 두 서버 차례로 · `source.organizeImports` 는 알린 주 서버에만) · `AUX5`(순수: Biome·oxlint 감지 — 설정 이름마다·가장 가까운 것·도구마다 따로·루트 밖) · `AUX1`·`LSS1` 보강(순수: JSON·CSS 의 Biome·`.css` 만·languageId `json`·`css`) · `ASB7`(제품 경로: 주 서버 없이 JSON·CSS 에 Biome 만 그 languageId 로·같은 클라이언트·`.scss`·`.less` 엔 안 붙음·붙지 않은 문서의 정보 명령·신뢰 관리는 「없음」·정보 명령은 Biome 줄만·신뢰 관리 상자·`⌘.` 의 Biome 항목 resolve·저장 시 `source.fixAll`) · `ASB6`(제품 경로, Biome·oxlint 꼴 가짜 서버: 설정 셋이면 ESLint·Biome·oxlint 가 저장소 `node_modules/.bin` 에서 함께 떠 진단이 서버마다 제 칸에·설정 답은 ESLint 만·정보 줄 셋이 표 순서로 · `⌘.` 가 네 서버에 물어 주 서버 먼저 표 순서로 합치고 Biome 의 지연 항목은 Biome 에 resolve · 저장 시 `source.fixAll` 이 셋 모두에).

### 8.3 관측 가능성과 민감정보

editor event는 처음부터 하나의 domain schema를 공유하되 문서 원문을 기본 trace에 넣지 않는다.

- 최소 event: `editor.opened`, `editor.changed`(revision/byte count만), `editor.save-started`, `editor.save-completed`, `editor.conflict`, `editor.watch-invalidated`, `editor.tool-started/completed`, `editor.bridge-overflow`.
- path는 grant-relative 또는 익명화한 값만 artifact에 남기고 capability, full text, diff blob, diagnostic message 원문, tool stdout/stderr는 기본 제외한다.
- control-plane/bridge event를 trace에 넣는 PR은 먼저 [facade-contracts.md](facade-contracts.md)와 [trace-replay.md](trace-replay.md)의 event/redaction/replay 의미를 갱신한다.
- failure artifact를 fixture로 승격할 때 [project-rules.md](project-rules.md)의 공통 redaction guard를 사용한다. source code에 token이 bare text로 들어갈 수 있어 자동 guard만으로 충분하다고 간주하지 않고 사람 검토를 요구한다.
- E2E artifact는 semantic summary와 redacted screenshot을 기본으로 하고, 실제 사용자 repository를 자동 캡처하지 않는다.

### 공유 정본의 문서 동기화와 뷰별 provider

LSP version은 `document_state.State.notifications.lsp_version`이 소유한다.
`notifyDocumentEdit`는 같은 문서 revision에 한 번 version과 백업 debounce를 갱신한다.
`refreshViewAfterEdit`는 각 뷰의 구문 트리, semantic/inlay/symbol/highlight/fold 상태와
줄·스크롤·hit cache를 갱신하며 문서 통지를 다시 보내지 않는다. 구문 트리는 현재 뷰별 provider다.

LSP Client의 OpenDoc는 등록 문서의 안정 handle과 read pin으로 연결을 합친다.
같은 State를 연결한 두 Term은 서버에 didOpen과 version별 didChange를 각각 한 번 보낸다.
한 뷰가 닫혀도 다른 뷰가 남으면 연결을 유지하고, 마지막 대상이 사라진 pump에서 didClose 뒤
pin을 해제한다. 서버 종료와 연결 실패도 pin을 정산한다. 보낼 문서 entry capacity와 pin은
didOpen 전송 전에 준비해 전송 성공 뒤 기록 할당 실패로 다시 열지 않는다.

진단은 version을 확인해 연결 뷰 모두에 게시한다. 뷰별 provider 요청의 응답은 대표 surface가
아니라 같은 Client 문서에 속한 실제 waiting seq의 뷰로 돌려준다. 같은 정본에 대한
WorkspaceEdit는 모든 뷰의 stale 검증을 한 뒤 정본별 한 번 적용한다. 경로가 같아도 State가
다르면 기존 독립 모델 검증과 적용을 유지한다. 경로 identity와 provider 캐시 공유는 별도다.

근거는 [LSP 문서 동기화 명세](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#textDocument_synchronization)와
Maru의 [공유 문서 계획](plans/editor-shared-document.md)이다. 제품 split UI와 실제 공유 OS IME는
이 동기화 계약 밖의 후속 gate다.


### LSP·formatter native 생성 경계 (2026-11-04)

두 실행기는 `macos_spawn.spawnGrouped`의 `SETPGROUP`으로 생성 시 그룹을 세운다.
부모·자식의 `setpgid` 경쟁과 fork 후 child 준비 코드를 없앴다. cwd는 열린 디렉터리 FD로
전달하고, 표준 FD 원본을 먼저 고정한 뒤 매핑하며 `CLOEXEC_DEFAULT`로 주변 FD를 상속하지 않는다.
LSP의 argv 임시 메모리는 생성 호출 안의 arena가 소유하고 모든 OOM에서 파이프도 회수한다.
LSP 생성 실패는 기존 재시작/backoff로, formatter 생성 실패는 `spawn_failed`로 전달한다.
실제 실행된 도구의 126/127 종료는 그대로 `exited`다. 부모 비차단 FD 설정은 자식 게시 전에 검사한다.
formatter의 시한은 준비 시작부터 한 번만 잡는다. native 생성 syscall 자체를 선점 중단하는 계약은 아니다.
기존 tick drain·작업 스레드·그룹 종료/거두기 계약은 유지한다. 검증 범위는
[구현·검증 계획](plans/editor-grouped-spawn.md)을 따른다.
