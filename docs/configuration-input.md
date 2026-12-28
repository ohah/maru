# 설정 — 입력과 키바인딩

키 입력 관련 설정의 배경이다. `input.page-keys`·`input.shift-enter`·`input.ime-enter`의 선택지와 `keybind` 줄 형식을 적는다. 단축키 체계 전반은 [키 입력과 단축키](key-input-and-shortcuts.md)가 소유한다.

> 키 표와 파일 형식은 [설정(config) 파일](configuration.md)이 소유한다. 키별 배경은 [텍스트·테마](configuration-text.md) · [입력·키바인딩](configuration-input.md) · [셸·환경](configuration-shell.md)로 나뉜다.

### PageUp/PageDown (`input.page-keys`)

메인 화면(셸 프롬프트)에서 PageUp/PageDown를 어떻게 다룰지 정한다. **alt 화면(vim·less 등)에선
어느 값이든 항상 `\e[5~`/`\e[6~`를 앱으로 보내** 앱이 자체 페이징한다.

- `scroll` (기본): Terminal.app/iTerm2처럼 메인 화면에서 Maru 스크롤백을 한 페이지씩 스크롤한다.
  셸로 `\e[5~`를 보내지 않아 **셸 keymap(vi/emacs)·프레임워크와 무관하게 입력줄이 안 깨진다** —
  Mac 관례이자 가장 견고하다. 메인 화면 앱(드물게 PageUp을 쓰는 TUI)에는 키가 전달되지 않는다.
- `passthrough` (opt-in): xterm/Ghostty처럼 메인 화면에서도 `\e[5~`/`\e[6~`를 PTY로 보낸다.
  레퍼런스와 일치하지만 셸 프롬프트에서 깨진다 — emacs keymap은 BEL+`~`를 입력줄에 박고, **vi
  keymap은 끝 `~`를 vi-swap-case로 해석해 대소문자를 토글한다**(실측 확인). xterm 순정이 필요할 때만.

> `Shift+PageUp`/`Shift+PageDown`은 이 설정과 무관하게 항상 스크롤백을 스크롤한다.

### Shift+Enter (`input.shift-enter`)

Shift+Enter를 어떻게 인코딩할지 정한다. macOS 터미널의 키 인코딩은 Shift를 Enter에 반영하지 않아, 기본 동작이면
Shift+Enter가 일반 Enter와 똑같은 `\r` 한 바이트를 보낸다 — 그래서 셸/CLI가 둘을 **구분하지 못해** 줄바꿈이 아니라
명령 실행이 된다. Option(Alt)+Enter는 `\x1b\r`(ESC+CR)이라 앱이 별도 키로 인식해 멀티라인 줄바꿈으로 처리한다.

- `newline` (기본): Shift+Enter를 **Option+Enter와 같은 바이트**로 보낸다 — kitty 키보드 프로토콜이 꺼진 일반
  셸에선 `\x1b\r`(ESC+CR), 켜진 앱에선 `\x1b[13;3u`(Alt+Enter via CSI u). 어느 쪽이든 Option+Enter와 **항상 같은**
  시퀀스라(내부적으로 Meta 수정자로 바꿔 인코딩한다), Claude Code 등 CLI/TUI가 줄바꿈(전송 없이 다음 줄)으로
  인식한다 — 모던 에디터/브라우저의 Shift+Enter 기대치와 일치한다.
- `native` (opt-out): Shift를 인코딩에 반영하지 않는 기존 터미널 동작. 일반 셸에선 `\r`(일반 Enter와 동일),
  kitty 키보드 프로토콜이 켜진 앱에선 `\x1b[13;2u`(CSI u). xterm/Ghostty 순정 동작이 필요할 때만.

> Shift는 chord modifier가 아니라 IME 키 트랜잭션을 거쳐 들어오므로, 이 변환은 **모달(Find의 Shift+Enter=이전
> 매치 등)이 키를 소비하지 않고 PTY로 내려보내는 경우**에만 적용된다. IME 조합 중 Shift+Enter도 같은 규칙을 따른다.

> 변환은 keybind 해석 **앞에서** 일어난다(Shift+Enter를 Option+Enter로 바꾼 뒤 resolver가 본다). 그래서
> `keybind = Opt+Enter = <action>`을 두면 Shift+Enter도 그 action을 발동하고, `keybind = Shift+Enter = <action>`은
> `newline`에선 닿지 않는다(변환이 먼저 적용됨). Shift+Enter에 직접 바인딩을 걸려면 `native`로 둔다.

### IME 조합 중 Enter (`input.ime-enter`)

한글 등 IME 조합 중에 Enter를 눌렀을 때의 동작이다. macOS 입력기는 이 Enter를 **조합 확정**에만 쓰고 개행은
소비하므로(Terminal.app/Ghostty 기본), 기본 동작이면 Enter를 한 번 더 눌러야 줄바꿈/실행이 된다. 웹 브라우저의
터미널은 확정과 개행을 한 번에 처리한다 — 그 동작을 기본값으로 둔다.

- `newline` (기본): 조합을 확정하면서 그 Enter의 **개행도 함께 보낸다**(엔터 한 번에 확정+실행 — 브라우저 동작).
  확정 텍스트 전송 뒤 Enter를 replay하며, 입력기가 Enter를 이미 소비했으므로 중복 개행은 생기지 않는다.
- `commit-only` (opt-out): 조합만 확정하고 개행은 보내지 않는다(macOS 네이티브 입력기 기본). 확정 후 Enter를
  한 번 더 눌러야 개행된다.

> `input.shift-enter`와 직교한다 — IME 조합 중 Shift+Enter를 확정하면, replay되는 Enter가 `input.shift-enter`
> 규칙대로 인코딩된다(`newline`이면 `\x1b\r`).

### 키바인딩 (`keybind`)

`keybind = <조합> = <action>` 한 줄에 하나씩, 여러 줄을 둘 수 있다(값 안에 `=`가 한 번 더 있는
형태다 — config의 첫 `=`는 `keybind` key를, 두 번째 `=`는 조합과 action을 가른다).

```conf
keybind = Cmd+T = new_tab
keybind = Cmd+W = close_tab
keybind = Cmd+Shift+Right = next_tab
keybind = Cmd+Shift+Left = previous_tab
keybind = Ctrl+Cmd+1 = select_tab:0
keybind = Cmd+D = unbind
keybind = F2 = text:hello
keybind = Cmd+E = ctrl:[
keybind = F4 = esc:[2J
```

- **조합**: `Cmd`/`Ctrl`/`Alt`/`Shift`(대소문자 무관)를 `+`로 잇고 마지막에 키. 키는 글자 한 자,
  숫자, `Esc`/`Tab`/`Enter`/`Space`/`Backspace`/`Up`/`Down`/`Left`/`Right`/`F1`~`F24`, 그리고 `+`
  자체는 `Plus`, `=`는 `Equal`로 쓴다 — `=`는 줄 구분자라 글자로 적으면 거기서 잘린다(예: `Cmd+Equal`).
  modifier는 정확히 비교하므로 Shift로 나오는 글자는 Shift까지 적는다(US 배열 ⌘+ = `Cmd+Shift+Plus`).
- **action**: 워크스페이스 `new_tab`·`close_tab`·`next_tab`·`previous_tab`·`select_tab:N`(N=0부터),
  포커스 기반 닫기 `close_focused`, Term 전용 `new_term`·`close_term`·`next_term`·`previous_term`, 분할 `split_horizontal`·`split_vertical`,
  같은 로컬 파일의 공유 뷰 분할 `split_editor_right`·`split_editor_left`·`split_editor_down`·`split_editor_up`
  (오른쪽 기본키 `Cmd+\`, 편집기 컨텍스트; 나머지는 기본키 없음),
  pane 포커스 `focus_pane_left`·`focus_pane_right`·`focus_pane_up`·`focus_pane_down`, split 순환 `next_pane`·`previous_pane`,
  폰트 크기 `increase_font_size[:N]`·`decrease_font_size[:N]`(N=한 번에 바꾸는 보폭 pt, 양수만 — 숫자 없으면 1pt.
  예: `Cmd+Equal = increase_font_size:2`로 기본 ⌘=의 보폭을 바꾼다)·`reset_font_size`·`set_font_size:N`
  (N=절대 pt, 6~72로 클램프 — 예: `Ctrl+Cmd+1 = set_font_size:14`로 크기 프리셋), 그리고 `select_all`·
  `clear_screen`(화면+스크롤백 비우기, 빌트인 ⌘K — alt 화면 무동작, 셸 프롬프트면 ^L로 재그림. 자세히는
  [키 입력과 단축키](key-input-and-shortcuts.md))·`toggle_find`·`toggle_find_replace`
  ·`editor_save_as`(빌트인 `⇧⌘S`, 이름 있는 일반 로컬 네이티브 문서의 다른 이름으로 저장)
  ·`show_project_search`(빌트인 `⇧⌘F`, 현재 창의 확인된 로컬 탐색기 루트 검색)
  ·`toggle_find_match_case`(빌트인 `⌥⌘C`)·`toggle_find_regex`(빌트인 `⌥⌘R`, 편집기·터미널 스크롤백 정규식)
  ·`toggle_find_whole_word`(빌트인 `⌥⌘W`)
  ·`toggle_find_in_selection`(빌트인 `⌥⌘L`)·`toggle_find_diff_side`(빌트인 `⌥⌘D` — 비교 뷰에서
  검색할 열을 왼쪽↔오른쪽으로 넘긴다. 비교 Term 이 아니면 무동작이고, 안 넘긴 동안은 「선택이 있는
  열, 없으면 왼쪽」이 답한다) — **다섯 모두 편집기 문서를 검색 중일 때만 뜻이 있다**
  (스크롤백·웹은 이 값을 안 읽는다. 웹은 WebKit 에 낱말 경계가 없어 셋에 다 걸면 거기서만 조용히
  무시된다 — [visual-mapping §5.1](native-editor-visual-mapping.md)). 켠 규칙은 카운터 앞에
  `Aa`·`W`·`Sel` 로 뜨고, 비교 뷰에서는 검색 중인 열이 `L`·`R` 로 함께 뜬다 — **왼쪽은 언제나 옛
  판이라**, 그 표시가 없으면 방금 추가한 이름을 찾다 만난 0을 설명할 길이 없다. **찾기가 떠 있는 동안 눌러야 한다** — 오버레이가 열리면 키를 전부
  소비하므로 그 chord 들은 사전 가로채기로 처리되고, 닫혀 있으면 무동작이다.
  「선택 영역 내에서만」의 범위는 **찾기를 여는 순간**의 선택 사본이라 그 뒤 선택이 움직여도
  안 흔들린다(현재 일치가 선택을 옮기는 계약과 같은 필드를 두 뜻으로 쓰지 않기 위해서다)
  (찾기를 **바꾸기 줄과 함께** 연다 — 빌트인 `⌥⌘F`. 이미 열려 있으면 닫지 않고 바꾸기 줄만 켜므로
  `⌘F`로 친 검색어가 살아 있다. 바꾸기는 **편집기 문서에서만** 동작한다 — 스크롤백·웹 페이지는
  읽기 전용이라 그 대상에서는 줄이 뜨지 않는다)·`find_next`·
  `find_previous`·`toggle_command_palette`·`toggle_settings`(세팅 화면 ⌘,)·`toggle_inspector`(Terminal Inspector ⌥⌘I — Chromium 탭에서는 그 키가 개발자 도구를 연다,
  사용자 지정·unbind는 공통 키바인딩 규칙을 따른다)·`show_downloads`(Chromium 탭의 다운로드 목록 창 ⇧⌘J —
  다른 액션처럼 키바인딩으로 바꾸거나 끌 수 있다)·`view_page_source`(Chromium 탭의 페이지 소스 보기 ⌥⌘U — 문서 주소에
  `view-source:` 를 붙여 오른쪽 앞 탭으로 연다. 활성 탭이 Chromium 탭이 아니거나 문서가 http·https 가 아니면 아무 일도 하지 않는다)·`print_page`(Chromium 탭 인쇄 ⌘P —
  페이지가 ⌘P 를 스스로 쓰면 페이지 것이고, 아니면 macOS 인쇄 창이 뜬다. 활성 탭이 Chromium 탭이 아니면 아무 일도 하지 않는다)·`toggle_devtools`(Chromium 탭의
  개발자 도구 — 같은 탭 안에 붙거나, DevTools 의 「분리」를 고르면 제 창에 뜬다. 제 창에 있을 때 페이지에서 부르면 그 창을 앞으로 가져오고, 그 창에서 부르면
  끝낸다. 기본 키는 없고, Chromium 탭에서는 `toggle_inspector` 의 키(⌥⌘I)가 이 동작을 한다)·`new_task`(새 작업 창 ⇧⌘N)·`past_sessions`([이전 대화](agent-session-list.md) 찾아 잇기 ⇧⌘H)·`next_waiting_task`(나를
  기다리는 다음 작업으로 ⇧⌘U)·`toggle_task_list`(사이드바를 작업 ↔ 워크스페이스로 ⇧⌘L)·`show_task_changes`(보고 있는 작업이 바꾼 것 보기 — 기본 키 없음; `past_sessions` 말고는 모두 [작업 목록](task-list.md))·`show_slack`·`show_notion`·`show_jira`·`show_github`([서비스 화면](service-views.md) ⌃⌘S · ⌃⌘N · ⌃⌘J)·`reset_settings`
  (설정을 기본값으로 되돌리는 통합 리셋 — 커맨드 팝업 "Reset All Settings to Defaults". 단
  `session.keep-alive-after-quit`은 위 소유권 예외대로 현재 값을 보존·materialize하고, 나머지 config 파일의
  schema·특수 키·주석은 내장 기본 상태로 돌린다).
- **편집기 전용 action**: `toggle_editor_wrap`(그 뷰의 줄 바꿈 토글)·`fold_all`·`unfold_all`·
  `fold_level_1`·`fold_level_2`·`fold_level_3`·`toggle_symbol_picker`·`delete_lines`(빌트인 `⇧⌘K`)·
  `duplicate_lines`·`move_lines_up`·`move_lines_down`·`indent_lines`·`outdent_lines`·
  `transform_to_uppercase`·`transform_to_lowercase`·`add_next_occurrence`·`jump_to_bracket`·`add_cursor_above`·`add_cursor_below`·
  `next_conflict`·`prev_conflict`(`F7`/`⇧F7` — 파일 안 다음/이전 충돌 구간, [병합 충돌 해결](editor-merge-conflicts.md) S5)·
  `next_diagnostic`·`prev_diagnostic`(`F8`/`⇧F8` — 다음/이전 진단, [시각 매핑](native-editor-visual-mapping.md) §5.4; VS Code
  `editor.action.marker.next/prev` 와 같은 키)·`show_hover`(caret 자리의 호버 박스 — 진단 메시지 + 언어 서버 hover, [툴링](editor-surface-tooling.md)
  §8.2b. **기본 chord 없음** — VS Code 의 `⌘K ⌘I` 는 두 단계 chord 라 키 계약에 없다)·`goto_references`(`⇧F12` — 참조 피커, §8.2l)·`goto_implementation`·`goto_type_definition`·`goto_declaration`(**기본 chord 없음** — 팔레트만, §8.2m)·`goto_definition`(`F12`·`⌘클릭` — 언어 서버의
  정의로, §8.2c)·`navigate_back`·`navigate_forward`(`⌃-`·`⌃⇧-` — 이동 스택 뒤로/앞으로, [시각 매핑](native-editor-visual-mapping.md) §5.2;
  편집기 Term 에서만 — 터미널에서는 `⌃-` 가 PTY 로 간다)·`trigger_parameter_hints`(`⇧⌘Space` — 시그니처 힌트, §8.2d)·
  `reparse_syntax`(기본 단축키 없음 — 팔레트 「Developer: Reparse Syntax」; 일반 문서의 구문 분석을 명시적으로 재시도하며 본문·조합·선택·Undo는 유지)·
  `format_document`(`⇧⌥F` — 언어 서버로 문서 전체 포맷, §8.2e; 서버가 포맷을 못 하면 무동작; 외부 포매터가 정해진 언어는 그것 — `editor.formatter.<언어>`, §8.2t; 저장 시 포맷은 설정 `editor.format-on-save` — §8.2r)·
  `rename_symbol`(`F2` — caret 아래 낱말을 씨앗으로 상자를 열고 `Enter` 면 언어 서버의 rename; 여러 파일이면 관련 파일 전부 저장, §8.2f)·
  `undo_workspace_edit`(기본 chord 없음 — 팔레트 「Editor: Undo Last Rename」; 마지막 rename 의 모든 파일이 그대로일 때만 되돌린다)·
  `trigger_suggest`(`⌃Space`·`⌥Esc` — 자동완성 목록을 지금 자리에서 연다, §8.2g; 설정 `editor.quick-suggestions` 를 꺼도 온다)·
  `quick_fix`(`⌘.` — caret/선택 자리의 진단을 문맥으로 언어 서버의 code action 을 메뉴로 낸다, §8.2h; 고르면 WorkspaceEdit 적용) — **줄 조작
  넷**(삭제·복제·이동·들여쓰기)은 [문서 모델](native-editor-document-model.md) §3.9a가 소유하고,
  대상은 **선택이 걸친 줄들**이며 전체가 undo 하나다. 들여쓰기·내어쓰기는 **선택이 여러 줄일 때의
  `Tab`·`⇧Tab`** 으로도 닿는다(선택이 한 줄 안이면 그 파일의 들여쓰기 단위 — 탭 파일이면 탭 문자, 공백 파일이면 다음 탭 스톱까지 공백). 레벨은 중첩 **겹수**다(1이 문서
  맨 바깥이고, 레벨끼리는 합치지 않고 갈아 끼운다 —
  [visual-mapping §4.1f](native-editor-visual-mapping.md)).
  `toggle_symbol_picker`는 **파일 안 심볼을 필터해 그 자리로 간다**(VSCode `⇧⌘O`. 찾기가 모든 글자에서
  문자열을 보는 것과 달리 **심볼 이름만** 본다 — [native-editor-ui.md §7.5](native-editor-ui.md)).
  `jump_to_bracket`은 **caret 옆 괄호의 짝으로 간다** — 대상은 괄호 셋뿐이고(따옴표는 여는 것과 닫는
  것이 같아 깊이를 못 센다), 짝 있는 괄호 옆이 아니면 구문 트리가 있으면 감싸는 쌍의 닫는 괄호로(그것도 없으면 다음 여는 괄호로)
  가고 트리가 없으면 안 움직인다([문서 모델](native-editor-document-model.md) §3.9c).

  ~~**chord 가 붙은 것이 일곱이다**(2026-09-05 실측)~~ → **열넷이다**(2026-09-07 재실측):
  `toggle_symbol_picker`(`⇧⌘O`) · `toggle_editor_wrap`(`⌥Z`) · `delete_lines`(`⇧⌘K`) ·
  `duplicate_lines`(`⇧⌥↓`) · `move_lines_up`/`_down`(`⌥↑`/`⌥↓`) · `add_next_occurrence`(`⌘D`) ·
  `jump_to_bracket`(`⇧⌘\`) · `add_cursor_above`/`_below`(`⌥⌘↑`/`⌥⌘↓`) ·
  `column_select_up`/`_down`/`_left`/`_right`(`⌥⇧⌘` 방향키). **없는 것은 열이다**:

  **그 셋(`⌘D`·`⌥⌘↑`·`⌥⌘↓`)은 배선만 돼 있고 제품에서 죽어 있었다**(2026-09-06 사용자 확인) —
  AppKit 메뉴바 keyEquivalent 가 먼저 먹었다. 그리고 **팔레트가 그 키들을 「없음」으로 보여 주고
  있었다**(`chordForAction` 이 컨텍스트 표를 안 봤다). 둘 다 닫혔고, 그 층은
  [키 입력과 단축키](key-input-and-shortcuts.md) 「메뉴 keyEquivalent 층」이 소유한다.

  **없는 열의 이유는 하나가 아니다**:

  | 이유 | 해당 action | 무엇이 막고 있나 |
  |---|---|---|
  | **뺏을 것이 없다** | `toggle_symbol_picker` | `⇧⌘O`가 기본 표 어디에도 없다. 배선 전에는 `resolve`의 fallthrough에서 `.ignored`라 **누르면 아무 일도 안 일어나는** 상태였다 |
  | ~~**Option 단독은 터미널 입력이다**~~ **→ 편집기 Term 컨텍스트가 푼다**(2026-09-03) | `toggle_editor_wrap` | VSCode는 `⌥Z`인데, 기본 표에 **Option만 쓰는 chord가 하나도 없다**(모든 `⌥`가 `⌘`과 함께다). 첫 Option 단독 바인딩은 터미널의 Meta/ESC 입력을 뺏는다 |
  | **`⌘` 없는 `⌥` 는 터미널 입력이다** | `duplicate_lines`·`move_lines_up`·`move_lines_down` | VSCode 는 `⇧⌥↓`·`⌥↑↓` 인데 기본 표에는 **`⌘` 를 안 낀 `⌥` chord 가 하나도 없다**(실측 0개 — 위 `toggle_editor_wrap` 과 같은 근거). 들여쓰기·내어쓰기는 `Tab`·`⇧Tab` 으로 닿으므로 이 부류가 아니고, `delete_lines` 는 `⇧⌘K` 가 비어 있어 빌트인이 있다 |
  | ~~**한 chord로 못 적는다**~~ → **풀렸다**(2026-09-07) | `fold_all`·`unfold_all`·`fold_level_1..3` | 아래 「접기 다섯의 chord」 |
  | **다른 키가 이미 닿는다** | `indent_lines`·`outdent_lines` | 선택이 여러 줄일 때의 `Tab`·`⇧Tab` 이 부른다([문서 모델](native-editor-document-model.md) §3.9a). 별도 chord 를 더하면 **같은 일에 두 입구**가 된다 |
  | **레퍼런스도 안 준다** | `transform_to_uppercase`·`transform_to_lowercase` | VSCode 도 기본 chord 없이 팔레트 전용이다. 뺏을 것이 없는 것이 아니라 **줄 것이 마땅치 않다** — 흔히 쓰는 조합은 이미 임자가 있고, 이 둘은 팔레트에서 부르는 빈도의 연산이다 |

#### 접기 다섯의 chord (2026-09-07)

**막고 있던 것은 「한 chord 로 못 적는다」였다** — VSCode 가 `⌘K ⌘0`·`⌘K ⌘J`·`⌘K ⌘1~3` 처럼 **두 키
시퀀스**를 쓰는데 `KeyChord` 는 수식자+키 하나이고, `⌘K` 는 `clear_screen` 이 갖고 있다.
(VSCode 쪽 chord 는 이 표가 2026-09-05 에 적어 둔 실측을 그대로 쓴다 — 이번 조각에서 원문을 다시
읽지는 않았다.)

**시퀀스를 만들지 않고 `⌘K` 선행만 뗀 모양으로 간다.**

| 액션 | chord | VSCode |
|---|---|---|
| `fold_all` | `⌥⌘0` | `⌘K ⌘0` |
| `unfold_all` | `⌥⌘J` | `⌘K ⌘J` |
| `fold_level_1`·`_2`·`_3` | `⌥⌘1`·`⌥⌘2`·`⌥⌘3` | `⌘K ⌘1`~`⌘3` |

- **다섯 자리가 전부 비어 있다**(2026-09-07 실측). 숫자 자리는 `⌘1~9`(탭 선택)와 `⌘0`(글꼴 초기화)뿐이라
  `⌥⌘` 를 낀 것은 임자가 없고, `⌥⌘J` 도 비어 있다. **뺏는 것이 하나도 없다.**
- **그래서 [diff·떠 있는 UI·설정](native-editor-ui.md) §9.1 의 경계 표와 안 부딪힌다.** 그 표가
  *"창·탭·앱 관리는 앱이 계속 먹는다"* 고 정했고 `⌥⌘[`·`⌥⌘]`(VSCode 의 커서 접기 자리)는
  `previous_term`·`next_term` 이 쓴다 — **그쪽을 뺏으면 예외를 하나 더 적어야 하는데, 빈 자리가
  다섯이나 있으므로 그럴 이유가 없다.**
- **터미널이 잃는 것이 0 이다**(2026-09-07 적대적 검증 3·4회차). 전역 표에 넣으면 터미널에서도 그
  chord 가 소비되는데(액션이 `false` 를 내도 키는 이미 먹었다), **그 다섯은 지금도 터미널에서 아무
  일도 안 한다** — resolve 가 *"안 묶인 Cmd → ignored"* 로 떨어뜨리기 때문이다(실측). 즉 「소비되지만
  아무 일도 안 남」에서 「소비되지만 아무 일도 안 남」으로 바뀔 뿐이다.
- **전역 표에 넣는다 — 컨텍스트 표가 아니다.** 다섯 다 **스스로 거절한다**(실측: `applyFold`·
  `unfoldAll` 이 `term.kind != .editor` 를 먼저 보고, 비교 뷰는 `foldsUnavailable` 이 거절한다).
  `jump_to_bracket`(`⇧⌘\`)·`toggle_symbol_picker`(`⇧⌘O`)와 **같은 부류**다 — 컨텍스트 표는 *"전역에
  못 넣는 것"*(터미널 입력을 뺏는 Option 단독)을 위한 자리이고, 이 다섯은 그게 아니다.
- **`⌥` 가 글자를 안 바꾼다**(2026-09-07 적대적 검증 5회차 — 이것이 안 맞았으면 자리 선택이 통째로
  틀렸다). macOS 에서 `⌥0` 은 `º` 를 내지만, Swift 가 chord 를 만들 때 **`charactersIgnoringModifiers`**
  를 쓰므로 `0` 으로 도달한다(실측). `⌥Z` 가 `Ω` 아닌 `Z` 로 오는 것도 같은 이유다.
- **`option-as-meta` 설정에 안 걸린다**(6회차). 입력기 우회 판정(`bypassMods`)에 **`.command` 가 늘**
  들어가므로 `⌥⌘` 조합은 그 설정과 **무관하게** 단축키 경로로 간다. **Option 단독(`⌥0`·`⌥J`)을 고르지
  않은 실질적 이유가 이것이다** — 그쪽은 `input.option-as-meta = false` 면 `resolveEditor` 까지 오지도
  않는다(이 문서의 「편집기 Term 컨텍스트」가 그 단서를 이미 적는다).
- **`⌥⌘` 가족에 이미 여럿이 산다**(실측): `⌥⌘C/W/L/D`(찾기 규칙) · `⌥⌘T`(새 웹 탭) ·
  `⌥⌘↑↓`(위/아래 커서) · `⌥⌘←→`(pane 포커스) · `⌥⌘[]`(Term 이동). 숫자·`J` 를 더하는 것은 그
  가족에 자연스럽다.
- **사용자 설정을 안 덮는다**(2026-09-07 적대적 검증 10회차). resolve 순서가 *"사용자 config 바인딩
  → 빌트인 → 안 묶인 Cmd → ignored"* 라, 이미 그 chord 를 쓰던 사용자는 **자기 것이 이긴다**. 그리고
  빌트인이므로 `=unbind` 로 끌 수 있다.
- **다섯 다 스스로 거절하는 것을 전수로 확인했다**(9회차). `fold_level_1~3` 은 `applyFold` 를 타고
  그 첫 줄이 `term.kind != .editor` 를 보며, **`unfoldAll` 은 별도 구현이지만 같은 가드 둘**
  (`kind` 와 `foldsUnavailable`)을 갖고 있다 — 한쪽만 보고 「다섯 다」라고 적을 뻔했다.
- **`fold`(개별 접기)는 chord 를 안 준다.** 그 액션은 없고, 개별 접기는 **gutter 화살표 클릭**이
  소유한다([시각 매핑](native-editor-visual-mapping.md) §4.1f).
- **사용자가 config 로 다시 쓸 수 있다**(2026-09-07 적대적 검증 11·13회차). `parseKey` 가 숫자와
  알파벳을 받고(`Alt+Cmd+0`·`Alt+Cmd+J`), `toConfigString` 이 숫자를 그대로 써서 **왕복이 성립한다** —
  세팅 GUI 의 keybind recorder 가 그 왕복 위에 선다.
- **팔레트가 발견성을 맡는다**(8·14·15회차). 다섯이 카탈로그에 **전부** 있어(실측) `chordForAction` 이
  전역 표에서 chord 를 읽고, `formatChord` 가 숫자를 그대로 그린다. **모디파이어 홀드 HUD 는 이
  경로가 아니다** — 그 배지는 chrome 요소(사이드바·탭)용이라 편집기 액션을 안 다룬다.
- **메뉴 keyEquivalent 층을 지나야 산다.** 이 다섯은 팔레트 카탈로그에만 있고 메뉴 항목이 아니므로
  ②가 뺏을 것이 없다 — 그 층의 규칙은 [키 입력과 단축키](key-input-and-shortcuts.md) 가 소유한다.

  **편집기 컨텍스트 기본키는 그 Term 에서만 선다**([키 입력과 단축키](key-input-and-shortcuts.md)
  「편집기 Term 컨텍스트」) — `toggle_editor_wrap`(`⌥Z`) · `duplicate_lines`(`⇧⌥↓`) ·
  `move_lines_up`/`_down`(`⌥↑`/`⌥↓`) · `add_next_occurrence`(**`⌘D`**). **전역 표는 안 바뀐다** —
  터미널에서 `⌘D` 는 그대로 좌우 분할이고, 편집기 안에서만 컨텍스트 표가 그 앞에 선다. 그 예외의
  근거는 그 문서의 「전역 chord 를 편집기가 가져가는 경우」가 소유한다.

  **`input.option-as-meta = false` 면 Option 단독 chord 는 안 선다** — Swift 가 그 키를 입력기로 보내
  resolver 까지 오지 않는다(설정이 이긴다). 그때는 커맨드 팔레트와 **설정 창의 키바인딩 편집**으로
  다른 chord 를 준다. `⌘D` 는 `⌘` 를 끼므로 그 설정과 무관하다.

  **「Option 단독」 부류는 편집기 Term 컨텍스트가 푼다**([키 입력과 단축키](key-input-and-shortcuts.md)
  — 2026-09-03). 그 근거가 *"기본 표가 전역이라 터미널 Term 에서도 소비된다"* 였는데, **편집기 Term 에는
  PTY 가 없어** 그 Term 안에서는 뺏을 Meta/ESC 입력이 없다. 그래서 `toggle_editor_wrap`·`duplicate_lines`·
  `move_lines_up`/`_down` 은 **편집기 컨텍스트 기본키**로 설 수 있다. **접기 다섯도 섰다**(2026-09-07 — 위 「접기 다섯의
  chord」). 이 줄은 한동안 *"여전히 못 선다"* 로 남아 **같은 문서 안에서 갈려 있었다**(위 표는
  이미 「풀렸다」로 적고 있었다) — 2026-09-08 재실측이 고쳤다.

  **컨텍스트가 필요한 부류와 섞지 않는다.** 「편집기 Term 컨텍스트가 서야 한다」는 조건은
  **이미 남이 쓰는 chord를 양보받을 때**의 것이고(`⌘C` — 터미널 선택이 쓴다, native-editor §9.1),
  비어 있는 chord에는 해당하지 않는다. **컨텍스트 게이트는 액션 쪽이 이미 갖고 있다** —
  `toggle_symbol_picker`는 `symbolPickerReadiness`가 `.not_editor`를 먼저 답하므로 터미널 Term에서
  눌러도 전과 같다. 이 구분을 2026-08-27에 `⌘Z`·`⌘⇧Z`·`⌘S`가 먼저 세웠다
  (docs/plans/native-editor.md "키 chord").

  나머지 여섯은 그때까지 커맨드 팝업과 이 키바인딩으로 쓴다.
  편집기가 아닌 Term에서는 **무동작**이다(눌러도 아무 일이 없다).
- **`unbind`**: action 자리에 `unbind`를 적으면 그 조합의 **빌트인 기본 동작을 끈다**(예:
  `keybind = Cmd+T = unbind` → Cmd+T가 새 Term을 안 연다). 끈 조합은 빌트인 테이블을 건너뛰어
  `Cmd`+키는 아무 동작도 안 하고, 그 외 조합은 셸로 입력이 전달된다. 다른 action을 지정하면(덮어쓰기)
  그게 우선이라, `unbind`는 "끄기" 전용이다.
- **터미널 매크로**: action 자리에 아래 접두사를 쓰면 그 조합이 **셸로 바이트를 보낸다**(앱 동작 대신):
  - `text:<문자열>` — 문자열을 그대로 입력(예: `text:hello`).
  - `esc:<payload>` — `ESC`(0x1b)를 앞에 붙인 시퀀스(예: `esc:[2J` → 화면 지우기 `ESC [2J`).
  - `ctrl:<글자 한 자>` — 그 글자의 컨트롤 바이트(예: `ctrl:[` → `ESC`, `ctrl:c` → `Ctrl+C`).
    매핑 가능한 글자는 `@`, `A`~`Z`, `[`, `\`, `]`, `^`, `_`, `Space`, `?`다(C0 컨트롤).
  접두사인데 payload가 비었거나(`text:`) `ctrl:`이 글자 한 자가 아니거나 매핑 안 되면 그 줄만 무시(forgiving).
- **전역 단축키 (`global:`)**: 조합 앞에 `global:`을 붙이면 그 단축키를 **OS 레벨에 등록**해, Maru가
  활성 창이 아니어도 동작한다(`keybind = global:<조합> = <전역 action>`). 전역 action은:
  - `toggle_window` — 창이 숨김/비활성이면 보이고 앞으로(show + 활성화), 이미 활성+보임이면 숨긴다(토글). 창이 여럿이면 첫 창이 대상이다.
  - `show_window` — 항상 창을 보이고 앞으로 가져온다(숨기지 않음).
  - 둘 다 창이 하나도 없으면(`window.quit-after-last-window-closed = false` 로 Dock 에 남은 앱) 빈 새 창을 연다.
  - `toggle_quick_terminal` — quick terminal(별도 세션 오버레이 패널, 화면 상단 드롭다운)을 토글한다.
    첫 호출에서 두 번째 셸 세션을 띄우고, 다시 누르면 숨긴다. 화면 위에서 슬라이드해 내려오고/올라가며,
    포커스를 잃으면(다른 창/앱 클릭) 자동으로 숨는다.

  예: `keybind = global:Cmd+Alt+Space = toggle_window`. 전역 단축키는 **별도 네임스페이스**라 같은 조합을
  in-app 바인딩으로도 둘 수 있고(충돌 아님), 전역끼리만 중복을 막는다(첫 줄 우선). 매핑 가능한 키는 글자/
  숫자/`Space`/방향/`F1`~`F20` 등이며, `+`(Plus)·`Insert`처럼 macOS 가상 키코드가 없는 키는 등록에서 제외된다.
- 같은 조합을 두 번 바인딩하면 **첫 줄이 이긴다**(in-app은 action·`unbind`·매크로 통틀어 조합당 한 줄, 전역은
  전역끼리 — 중복은 무시 + diagnostic). 한 조합을 in-app 앱 동작과 매크로에 동시에 못 묶는다(첫 줄 우선이라
  충돌이 안 생긴다). 조합/action을 못 읽으면 그 줄만 무시(forgiving).

> **현재 범위**: in-app 키바인딩(앱 액션·`unbind`·터미널 매크로)은 `KeyBindingResolver`로 동작에
> 연결된다. 전역 단축키(`global:`)는 config 파싱 → OS 등록용 키코드 매핑 → macOS Carbon
> `RegisterEventHotKey` 등록 → 동작(창 토글/표시, quick terminal 토글)까지 동작한다(앱이 비활성이어도
> 발화). quick terminal의 슬라이드 애니메이션과 `auto-hide` 포커스 정책은 구현됐다. Esc 숨김은 vim 등 terminal
> 입력과 충돌하므로 의도적으로 채택하지 않는다.
