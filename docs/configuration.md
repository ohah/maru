# 설정(config) 파일

Maru는 시작 시 사용자 설정 파일을 읽어 폰트·색·커서를 적용한다. 이 문서는 파일 위치, 형식, 키,
검증 동작을 정한다. 설정은 **선언적**이고 **forgiving**하다 — 설정 파일이 없거나 일부 줄이 틀려도
터미널은 정상 동작한다.

> 이 문서는 config 토대의 appearance(폰트/테마/커서) + 키바인딩 파싱을 다룬다. 메뉴의 수동 Reload Config·
> Reset to Defaults는 구현됐고, schema 기반 설정 UI는 진행 중이다([세팅 페이지 전략](settings-page.md)).
>
> **여기 있는 키와 파일 위치는 데스크톱 것이다.** 모바일은 파일도 스키마도 따로 두고, 파서·resolve
> 규율만 공유한다 — 무엇을 싣고 어디에 두는지는 [모바일 config](mobile-config.md)가 소유한다.
> 파일 변경 자동 감지 reload 는 `behavior.auto-reload`(기본 on, macOS)로 섰다. 남은 bespoke 위젯은 후속 단계다(아래 "범위와 후속" 참조).
> 수동 reload의 scrollback·ambiguous/emoji width·ANSI palette·default color·cell metric snapshot은 열린
> in-process terminal과 `runtime_core_command_v1`을 협상한 현재 host-backed terminal에 적용된다. capability
> 없는 구 host의 기존 runtime은 legacy scroll 외 config command가 degraded no-op이다. 새 host-backed terminal은 같은 snapshot을
> `runtime.spawn_full`에 실어 reader 시작 전에 적용하므로 첫 output도 기본값으로 먼저 parse되지 않는다.
> 이 계약의 capability가 없는 이미 실행 중인 구 session host는 새 필드를 조용히 무시할 수 있으므로 config-bearing
> spawn을 거부하고 in-process terminal로 명시적으로 fallback한다. 잘못된 기본값으로 host runtime을 만들지 않는다.

## 문서 구성

이 문서는 **키 표와 파일 형식**을 소유한다. 표는 `build.zig`가 익명 import로 등록하고
`src/config/schema.zig`가 `@embedFile`로 박아 컴파일 타임에 검증하므로(스키마 키가 표에 있는지,
숫자 범위가 `parse_range`와 맞는지) **다른 파일로 옮길 수 없다**.

키별 배경 설명은 주제별로 나눠 소유한다.

| 문서 | 소유 |
|---|---|
| [텍스트와 테마](configuration-text.md) | `theme.preset` 프리셋, `text.ambiguous-width`, `text.emoji-width` |
| [입력과 키바인딩](configuration-input.md) | `input.page-keys`, `input.shift-enter`, `input.ime-enter`, `keybind` |
| [셸과 환경](configuration-shell.md) | `workspace.*`, `term`, `env.<KEY>`, `shell.*`, `shell-integration.ssh`, `ssh.*`, 저장소마다 두는 새 작업 폴더의 준비(`.maru/task.conf`) |

## 위치

다음 순서로 경로를 정한다.

1. 환경변수 `$MARU_CONFIG`가 있으면 그 경로.
2. 없으면 `$HOME/.config/maru/config`.
3. `$HOME`도 없으면 설정 없이 기본값으로 시작한다.

파일이 없으면 **에러가 아니라** 전부 기본값으로 시작한다(Ghostty와 같은 위치/관례).

## 형식

`key = value` 한 줄에 하나. `#`로 시작하는 줄과 빈 줄은 무시한다(Ghostty식). 값은 양끝 공백을
다듬되 **내부 공백은 보존**한다(예: 폰트명 `JetBrains Mono`). 따옴표는 쓰지 않는다.

### OS별 값 — 키에 `.windows`·`.macos`·`.linux`를 붙인다

**아무 키에나** OS 접미를 붙이면 그 OS에서만 적용된다. 한 config 파일을 여러 OS에서 공유(dotfiles)할 때
`shell.command = /bin/zsh` 한 줄이 Windows에서 깨지는 문제를 푼다. VS Code가 같은 문제를
`terminal.integrated.defaultProfile.windows`/`.osx`/`.linux`로 푸는 것과 같은 모양이다.

```conf
# 기본(접미 없는 줄)
shell.command         = /bin/zsh
# Windows에서만 이긴다
shell.command.windows = C:\Program Files\PowerShell\7\pwsh.exe
font.size.macos       = 14
font.size.linux       = 12
```

**접미 줄은 `그 자리에서` 적용된다 — 우선순위는 파일 순서가 정한다.** 이 파일 형식은 원래 순서 의존이므로
(아래 `theme.preset`·`keybind`) 접미만 예외로 두면 그 규약들이 깨진다. 그래서 접미는 "그 줄을 이 OS에서만
읽는다"는 뜻일 뿐이고, 나머지 규칙은 전부 그대로다.

```conf
shell.command         = /bin/zsh
# 뒤에 있으므로 Windows에서 이긴다
shell.command.windows = C:\...\pwsh.exe
```

- **덮어쓰려면 뒤에 둔다.** 대부분의 키는 나중 줄이 이기므로 접미 줄을 아래에 적는다. 반대로
  **`keybind`는 첫 줄이 이기므로** OS별 바인딩은 기본 줄보다 **위에** 적어야 한다(같은 chord일 때).
  그러면 뒤에 남은 기본 줄에 *"이미 바인딩된 키 조합 — 무시(첫 줄 우선)"* 경고가 뜬다 — **정상이다.**
  두 줄이 같은 chord를 노렸고 앞의 것이 이겼다는 뜻이지, 설정이 잘못됐다는 뜻이 아니다.
- **다른 OS의 줄은 값이 적용되지 않는다.** 다만 **키 이름은 검증**하므로 `bogus.setting.macos`는 어느 OS에서든
  "알 수 없는 키" 경고가 뜬다(값은 그 OS 것일 수 있으므로 값 검증은 하지 않는다).
- **모르는 이름은 접미로 치지 않는다.** `shell.command.freebsd`나 오타 `shell.command.window`는 통째로 키
  이름이 되어 경고가 뜬다 — 조용히 먹히면 사용자가 설정이 반영된 줄 안다. (`.osx`는 VS Code 철자라 받아들이되
  `.macos`를 권한다.)
- 접미는 **키 이름의 일부일 뿐**이라 값 파싱·검증은 기본 키와 완전히 같다.

**알려진 한계 — 설정 GUI는 접미를 모른다.** 사이드바 드래그·⚙ 토글·세팅 화면이 값을 파일에 되쓸 때는 항상
**기본 키**에 쓴다. 그래서 GUI로도 바꾸는 키에 접미를 쓰면 이렇게 된다.

| | 결과 |
|---|---|
| 접미 줄이 기본 줄보다 **뒤** | GUI 변경이 파일에 남지만 **화면에 반영되지 않는다**(접미 줄이 계속 이긴다) |
| 접미 줄이 **앞** | GUI 변경이 정상 반영된다 |
| GUI에서 기본값으로 되돌리기 | 기본 줄만 지워지고 접미 줄은 남는다 |

즉 **GUI로 만지는 키는 접미를 쓰지 않는 편이 낫다.** 접미는 `shell.command`·`font.size`처럼 파일로 관리하는
키에 쓰는 것을 전제로 한다. (`keybind`도 GUI 쓰기 경로가 접미를 모른다 — 파일로만 관리한다.)

```conf
# ~/.config/maru/config — 예시
font.family = JetBrains Mono
font.size = 14
font.line-height = 1.0
font.letter-spacing = 0.0

# 컬러 테마 프리셋(선택). 한 줄로 색 세트를 고른다.
# maru(기본)·ghostty·gruvbox-dark·solarized-dark·solarized-light·dracula·catppuccin-mocha·catppuccin-latte·light-pink·
# dark-pink·rose-pine·rose-pine-dawn·tokyo-night·nord·one-dark·one-light.
# 프리셋은 base다 — 아래 개별 theme.* 키를 프리셋 줄 *뒤에* 두면 그 색만 덮어쓴다.
theme.preset = maru

theme.background = #101010
theme.foreground = #e8e8e8
theme.cursor     = #ffffff
theme.selection  = #334455
# ANSI 16색 override(선택, 인덱스 0~15). 적은 인덱스만 덮으면 나머지는 xterm 표준색.
theme.palette.0  = #1c1c1c
theme.palette.1  = #d35f5f
# theme.min-contrast = 3.0   # 가독성 하한(WCAG 명암비) — 전경이 안 읽히면 밝은 배경에선 어둡게·어두운 배경에선 밝게. 0=끔

# 기본 모양 — 앱 DECSCUSR가 지정하면 그게 우선(CSI 0 SP q·RIS면 이 값 복귀)
cursor.shape = block
# true=앱(DECSCUSR)에 위임, false=앱 요청까지 덮어 커서 고정
cursor.blink = true
# 깜빡임 반주기(ms) — cursor.blink=true일 때
cursor.blink-interval-ms = 500
# cursor.blink-fade-ms = 120      # 깜빡임 전환 페이드(ms) — 기본 0(즉각 on/off), 값을 주면 부드럽게
# 커서 색 override(선택). 적으면 테마와 무관하게 커서만 그 색으로 칠한다. 안 적으면 테마를 따른다.
# cursor.color = #ff5555   # 커서 칸 배경(미지정 시 theme.cursor)
# cursor.text  = #101010   # 커서 위 반전 글자색(미지정 시 배경색)

window.padding-top    = 4
window.padding-right  = 8
window.padding-bottom = 4
window.padding-left   = 8
# 또는 대칭 alias: window.padding-x = 8 (좌우 동시), window.padding-y = 4 (상하 동시)
# 배경 투명도(0~1) — default 배경만 투명, 1=불투명
window.opacity        = 1.0
# 앱 frame-loop 주사율(Hz) — 30~120, 기본/권장 60
render.frame-rate     = 60
# 배경 이미지 PNG 경로(절대경로). 기본은 없음이라 이 줄은 예시로만 둔다 —
# 빈 값으로 적으면 "비어 있음" 진단이 뜬다(동작은 기본값 유지).
# window.background-image = /Users/me/wall.png
# 창 뒤 데스크톱 블러 반경(px) — 0=끔, opacity<1일 때만
window.blur           = 0
# 비활성 split pane 디밍(0~1) — 0=끔, 클수록 흐림
window.unfocused-dim  = 0.0
# config 파일이 바뀌면 자동으로 다시 읽기
behavior.auto-reload = true
# 마지막 창을 닫으면 앱 종료 — false 면 Dock 에 남는다
window.quit-after-last-window-closed = true
# split 경계선 두께(pt) — 0=숨김, 폰트 크기와 무관한 고정 pt
split.divider-thickness = 1.0
# 파일 패널 외부 링크: in-app | system
file-panel.external-link-target = in-app
# 파일을 열 때 탐색기 도크 자동 표시 (기본 false)
file-panel.show-explorer-on-open = false
```

## 키

| 키 | 타입 | 기본값 | 비고 |
|---|---|---|---|
| `ui.language` | `auto`\|`en`\|`ko` | `auto` | **UI 표시 언어.** `auto`는 OS 로케일을 따르고, 해석 실패·미지원 언어는 `en`으로 떨어진다. **기본값이 `auto`인 이유**: 화면이 이미 한국어라 `en`을 기본으로 두면 이 설정이 생기는 순간 한국어 사용자의 화면이 영어로 바뀐다. 바꾸면 **재시작 없이 다음 프레임에** 반영된다. 번역 범위는 앱 안에서 읽고 판단하는 표면(설정·안내·확인)이고 **메뉴바·CLI·로그는 영어 고정**이다 — 단일 출처: [다국어](i18n.md). 그 외 값은 무시 |
| `behavior.auto-reload` | 불리언 | `true` | **config 파일이 바뀌면 자동으로 다시 읽는다**(외부 편집기 저장 등 — 재시작·Reload Config 메뉴 없이). **폴링하지 않는다**: macOS 는 파일이 든 폴더(심볼릭 링크면 실제 파일의 폴더도)를 FSEvents 로 보고(임시 파일→rename 저장도 잡고 0.5초 안의 연속 저장은 한 번으로 모은다), **앱이 앞으로 올 때 한 번 더 확인한다** — 이 확인이 dotfiles 폴더 링크 재연결처럼 FSEvents 가 못 보는 경우를 메운다. 폴더를 만들지 않고(없으면 활성화 확인만), 홈·`/` 처럼 넓은 폴더는 FSEvents 로 보지 않는다(설정 파일이 홈 바로 아래면 앱으로 돌아올 때만 반영). **config 가 로컬 디스크가 아니면(SMB·NFS·iCloud 등) 자동으로 읽지 않는다** — 파일 접근이 앱을 멈출 수 있어서다(Reload Config 로). 다시 읽을지는 **내용**으로 판정한다 — 그 창이 마지막으로 읽거나 쓴 내용과 같으면(앱 자신의 세팅 화면 저장) 다시 읽지 않고, 다른 창이 세팅 화면에서 바꿔 쓴 값은 이 창도 읽는다. 아직 파일에 안 쓴 세팅 편집이 있으면 기다렸다가 둘 다 반영한다. 파일을 지우면 기본값으로 다시 읽는다. **스크롤백 줄 수가 줄어드는 것은 자동 다시 읽기에선 새로 여는 터미널부터** 적용한다(열린 터미널의 기록을 되돌릴 수 없이 지우지 않게) — 메뉴 Reload Config·세팅에서 스크롤백을 바꿀 때·전체 리셋은 바로 줄인다. 자동 다시 읽기가 먼저 새 내용을 읽었어도 메뉴 Reload Config 와 전체 리셋은 **모든 창**에서 미뤄 둔 축소를 마저 하고, 전체 리셋은 모든 창의 ⌘+/− 확대도 푼다(창마다 「본 내용」과 「따른 리셋」을 따로 든다 — `app_session/settings.zig` `reloadIfConfigFileChanged`). `false` 면 Reload Config 메뉴로만 반영. **감시는 macOS host 에만 있다**(다른 OS 는 이 키와 무관하게 Reload Config 로만) |
| `font.family` | 문자열 | `JetBrains Mono` | 내부 공백 보존. 비어 있으면 무시(기본 유지). **Windows**: 이 폰트가 설치돼 있지 않으면 `Cascadia Mono` → `Consolas` → `Courier New` 순으로 내려간다([windows-platform.md](windows-platform.md) §2e) — 기본값 `JetBrains Mono`는 Windows에 기본 설치되지 않기 때문이다. OS별로 다르게 두려면 접미를 쓴다(`font.family.windows = Cascadia Mono`) |
| `font.fallback` | 문자열(쉼표 구분) | (없음) | **폴백 폰트** 목록(예: `Apple SD Gothic Neo, Apple Color Emoji`). 주 `font.family`에 없는 글리프(한글·이모지·기호 등)를 그릴 때 이 목록을 앞에 두고 CoreText 기본 폴백을 뒤에 잇는다(`kCTFontCascadeListAttribute`). 각 항목은 앞뒤 공백 trim(내부 공백 보존). 잘못된 폰트명은 무시(best-effort). 비어 있으면 CoreText 기본 폴백만. **Windows**: DirectWrite의 자동 cascade가 `IDWriteFactory2` 이후에만 있어 목록을 앱이 든다 — 이 값 뒤에 내장 티어(`Malgun Gothic` → `Noto Sans KR` → `Microsoft YaHei` → `Microsoft JhengHei` → `Yu Gothic` → `Segoe UI Emoji` → `Segoe UI Symbol`)를 잇는다. **비워 둬도 그 티어는 동작한다** — 고정폭 라틴 폰트에 한글이 없어 비워 두면 한글이 빈 칸이 되기 때문이다(§2e 실측) |
| `font.family-bold` | 문자열 | (없음) | **bold(SGR 1) 글자용 폰트 패밀리**. 비어 있으면(기본) 주 `font.family`의 bold variant를 쓴다(variant가 없으면 regular 폴백 — 굵기를 합성하지 않음). 설정하면 bold cell을 이 패밀리로 그려 본문과 다른 글꼴로 강조할 수 있다. `font.fallback` cascade를 상속해 bold 한글·이모지도 폴백한다. 패밀리를 못 찾으면 주 폰트 bold로 폴백(best-effort) |
| `font.family-italic` | 문자열 | (없음) | **italic(SGR 3) 글자용 폰트 패밀리**. 비어 있으면(기본) 주 `font.family`의 italic variant를 쓴다(없으면 regular 폴백). italic 렌더는 이 기능과 함께 추가됐다(이전엔 SGR 3이 기울임으로 안 그려짐). bold+italic은 bold face(`font.family-bold` 또는 주 폰트 bold)에 italic을 더한다. 패밀리를 못 찾으면 주 폰트 italic로 폴백 |
| `font.ligatures` | 불리언 | `true` | **프로그래밍 합자**(`=>`·`!=`·`//` 등). 켜면 폰트가 정의한 `liga`/`clig`/`calt`를 그대로 두어 JetBrains Mono·Fira Code 같은 코딩 폰트가 이어진 모양으로 그린다. 끄면 셋을 모두 꺼 글자 그대로 그린다. **기본 켬**은 Ghostty(`-calt`로 꺼야 함)·kitty(`disable_ligatures none`)·WezTerm 관례를 따른 것이다(iTerm2만 기본 해제). 등폭 격자는 어느 쪽이든 유지된다 — 코딩 폰트의 합자는 대개 `calt`로 구현돼 칸마다 조각을 하나씩 놓기 때문이다 |
| `font.size` | 숫자 | `14` | 1~512 범위. 범위 밖/비숫자는 무시. ⌘+/⌘-(Bigger/Smaller)는 이 값을 **1pt씩** 바꾸고 ⌘0(Actual Size)이 복귀시킨다. 보폭은 설정 항목이 아니라 키바인딩이 정한다(`increase_font_size:N` — [configuration-input.md](configuration-input.md)) |
| `font.line-height` | 숫자 | `1.0` | 행간 배수. 1.0=CoreText 자동 cell 높이, 1.5=50% 더 큰 줄 간격. 0.5~3.0 범위. 범위 밖/비숫자는 무시. 늘어난 높이는 글자를 셀 안 세로 가운데로 그려 위아래 여백이 된다 |
| `font.letter-spacing` | 숫자 | `0.0` | 자간(논리 pt). 0=advance 그대로, 양수=칸 넓힘, 음수=칸 좁힘. -8~32 범위(음수 허용). 범위 밖/비숫자는 무시. 늘어난 폭은 글자를 셀 안 가로 가운데로 그려 좌우 여백이 된다 |
| `theme.preset` | 프리셋 이름 | `maru` | 이름 붙은 컬러 테마 **base**. 색 세트(배경/전경/커서/선택 + ANSI 16색)를 한 번에 고른다. `maru`·`ghostty`·`gruvbox-dark`·`solarized-dark`·`solarized-light`·`dracula`·`catppuccin-mocha`·`catppuccin-latte`·`light-pink`·`dark-pink`·`rose-pine`·`rose-pine-dawn`·`tokyo-night`·`nord`·`one-dark`·`one-light`. 개별 `theme.*` 키를 **이 줄 뒤에** 두면 그 색만 override(순차 적용, 나중 줄 우선). 그 외 값은 무시. [컬러 테마 프리셋](configuration-text.md#컬러-테마-프리셋-themepreset) 참조 |
| `theme.follow-system` | `true`\|`false` | `false` | **시스템 라이트/다크 외관을 따라 테마 색을 자동 전환**한다. `true`면 macOS가 라이트면 `theme.preset-light`, 다크면 `theme.preset-dark` 색 세트로 라이브 교체하고 외관이 바뀌면 즉시 따라간다. **켜져 있는 동안 `theme.preset`·개별 `theme.*` 색은 무시**되고 시스템이 색을 정한다(끄면 파일의 그 값으로 복귀). 시스템 외관 교체는 config 파일에 영속하지 않는다. 기본 `false`(현행 — 수동 테마) 전환 순간 `CSI ? 2031 h` 로 구독한 앱(Claude Code 등)에 `CSI ? 997 ; 1\|2 n` 색 구성 통지를 보내 앱이 테마를 따라온다(DECSET 2031 · `CSI ? 996 n` 질의) |
| `theme.preset-light` | 프리셋 이름 | `solarized-light` | `theme.follow-system`이 켜졌을 때 **라이트** 외관에 쓸 프리셋(위 `theme.preset`과 같은 이름 집합). 라이트 테마(`solarized-light`·`catppuccin-latte`·`light-pink`·`rose-pine-dawn`·`one-light`)를 권장 |
| `theme.preset-dark` | 프리셋 이름 | `maru` | `theme.follow-system`이 켜졌을 때 **다크** 외관에 쓸 프리셋. 다크 테마(`maru`·`gruvbox-dark`·`dracula`·`tokyo-night`·`nord`·`one-dark`·`rose-pine`·`dark-pink` 등)를 권장 |
| `theme.background` | `#RRGGBB` | `#101010` | 16진 색. 형식 오류는 무시 |
| `theme.foreground` | `#RRGGBB` | `#e8e8e8` | |
| `theme.cursor` | `#RRGGBB` | `#ffffff` | |
| `theme.selection` | `#RRGGBB` | `#334455` | 선택 하이라이트 배경 |
| `theme.palette.0`~`theme.palette.15` | `#RRGGBB` | xterm 표준색 | ANSI 16색(0~15) override — `ls`/`vim`/프롬프트 색 테마 완성용. 적은 인덱스만 덮어도 됨(나머지는 xterm 표준 폴백). 우선순위는 **OSC 4(앱 동적 설정) > config > xterm256**: 앱이 OSC 4로 색을 바꾸면 그게 우선이고, RIS·OSC 104(리셋) 후엔 다시 이 config 값으로 돌아온다. 범위 밖 인덱스(16+)·비정수 인덱스·형식 오류 색은 무시(그 인덱스는 기본 유지) |
| `theme.syntax.keyword`·`theme.syntax.string`·`theme.syntax.number`·`theme.syntax.comment`·`theme.syntax.property`·`theme.syntax.type`·`theme.syntax.function`·`theme.syntax.punctuation`·`theme.syntax.tag`·`theme.syntax.attribute`·`theme.syntax.invalid` | `#RRGGBB` | (파생) | **구문 강조 색을 역할별로 직접 정한다**(편집기·diff·파일 패널 편집기가 함께 쓴다). 안 정한 역할은 터미널 팔레트에서 파생한다 — keyword=밝은 magenta, attribute=magenta(ANSI 5), string=밝은 green, number=밝은 yellow, function=밝은 blue, property=white(ANSI 7), type=밝은 cyan, tag·invalid=밝은 red, comment·punctuation=전경색을 배경 쪽으로 흐린 색(property·attribute 는 2026-09-21 에 function·keyword 와 갈렸다 — visual-mapping §5.3). 그래서 **아무것도 안 정하면 지금과 같다**. **명시한 색은 대비 보정을 받지 않는다**(`theme.background`·`theme.foreground`와 같은 규율 — 보정은 프로그램이 고르는 ANSI 팔레트에만 건다). `theme.follow-system`이 켜져 있으면 다른 개별 `theme.*` 색과 함께 무시되고, `theme.preset`이 **뒤 줄**에 오면 지워진다(순차 적용). 형식 오류 색·모르는 역할 이름은 무시(그 역할은 파생 유지) |
| `theme.bold-is-bright` | `true`\|`false` | `false` | bold(SGR 1) 글자의 ANSI **indexed 전경(0~7)** 을 그 bright 짝(8~15)으로 올린다. `.default` 전경·`.rgb`·256색 cube(8~255)는 안 바꾼다(정의가 분명한 부분집합만). reverse(7)/conceal/blink-off 경로엔 적용 안 함(그 경로는 배경색을 그림). render-only(코어 셀·SGR 상태 불변). 베이스: xterm `boldColors`·Ghostty `bold-is-bright`와 같은 opt-in 트레이드오프 |
| `theme.min-contrast` | 실수(0.0~21.0) | `3.0` | **자동 대비 게이트** — 전경색이 배경 대비 이 명암비(WCAG contrast ratio)에 못 미치면 **색상(hue)은 보존한 채, 목표에 막 닿는 최소 변화량만** 보정해 읽히게 한다(이미 충분한 색은 무변경). `0`(또는 `1` 이하)=끔. 기본 `3.0`=WCAG 대형 텍스트/UI 컴포넌트 기준, 더 강한 대비는 `4.5`(WCAG 일반 텍스트 AA)로 올린다. **maru는 이 게이트를 켜서 출고한다**(Ghostty의 같은 기능 `minimum-contrast`는 기본이 `1`=끔). 켜서 출고하는 이상 보정이 기본 설정 전체에 닿으므로 **어둡게 하는 방향은 넓게, 밝히는 방향은 좁게** 연다. 적용은 **두 겹**이다: ① **ANSI 16색 팔레트**(프리셋·`theme.palette.N`·xterm 기본색)는 config resolve 시점에 선보정되고 OSC 4 팔레트 질의 응답도 이 보정값을 보고한다(화면과 보고 일치). 이 레이어는 **어둡게만** 보정한다 — 같은 팔레트가 ANSI **배경색**(SGR 40~47)으로도 나가므로 밝히면 다크 테마의 배경색이 회색으로 떠버린다. 따라서 **충분히 어두운 배경(번들 다크 프리셋)에선 팔레트 선보정이 무동작**이다(경계: 배경 luminance ≈ 0.05×(목표−1), 기본 3.0이면 ≈0.10). explicit `theme.palette.N`도 함께 적용되며, 원색 그대로 원하면 `0`으로 끈다. ② **렌더 per-cell 전경**은 프로그램이 escape로 직접 고르는 색이라, 렌더가 셀 단위로 **실제 칠해지는 배경**(선택/검색 하이라이트가 있으면 그 색, 없으면 reverse 반영한 자기 셀 배경) 기준으로 하한을 강제한다. **어둡게** 하는 보정은 모든 전경에 적용된다(라이트 배경에서 안 보이는 밝은 색 — truecolor 밝은 회백색을 본문에 쓰는 프로그램 등). **밝히는** 보정은 아래를 **전부** 만족할 때만 적용한다: **⒜ 셀에 명시 배경이 없고**(SGR 40~47/48 배경 셀 제외 — powerline 세그먼트·diff 블록의 의도한 색 조합 보존), **⒝ 전경이 truecolor 또는 256색 cube**(ANSI 16색·default 제외 — 번들 테마 팔레트·OSC 4 응답·theme 색은 프리셋의 선택이라 렌더가 안 뒤집는다), **⒞ faint(SGR 2)·reverse가 아님**(의도적 감쇠·반전 보존). 이 교집합이 겨냥하는 것은 **라이트 테마를 가정하고 truecolor로 색을 고른 프로그램이 다크 터미널에서 본문이 배경에 묻히는 경우**다(예: 실행 중에 터미널 테마를 바꾼 Claude Code 세션 — 그런 프로그램은 시작 시 배경을 한 번 감지해 팔레트를 고정하므로 종료 전까지 이전 테마용 색을 계속 쓴다). per-cell 보정은 렌더 전용이라 OSC 4/10/11 질의 응답엔 반영되지 않고, conceal(SGR 8)·blink-off(의도적 비표시)와 powerline/box/block 도형 글리프(이웃 셀과 색 이어붙임 이음매)는 제외한다. 밑줄·취소선 등 장식선은 셀 배경을 캐리하지 않아 **어둡게만** 보정한다(밝히면 글리프와 어긋난다). theme의 배경·전경(default)·커서·선택색은 안 바꾼다. 범위 밖/비실수는 무시(기본 유지) |
| `cursor.shape` | `block`\|`bar`\|`underline` | `block` | 커서 **기본** 모양. 앱이 `DECSCUSR`(`CSI Ps SP q`)로 모양을 지정하면 그게 이기고(vim이 normal/insert 모드마다 block↔bar를 바꾸는 표준 수단 — 설정이 이걸 덮으면 편집 모드 구분이 사라진다), 앱이 `CSI 0 SP q`로 지정을 거둬들이거나 `RIS`(`ESC c`)로 리셋하면 이 값으로 돌아온다. 즉 "아무도 지정하지 않았을 때의 모양"이다. 베이스: Ghostty `cursor-style`(같은 "설정=기본값" 모델). 설정을 바꾸면 라이브 터미널에도 즉시 반영되지만, **앱이 DECSCUSR로 모양을 지정 중인 터미널은 건드리지 않는다**(편집 중 커서가 튀지 않게). 그 외 값은 무시. `cursor.blink`가 "끔"을 강제하는 것과 달리 이 키가 기본값인 이유: blink는 사용자가 껐으면 끈 것이지만, 모양은 앱이 상태를 표현하는 수단이라 뺏으면 정보가 사라진다 |
| `cursor.blink` | `true`\|`false` | `true` | 커서 깜빡임. `true`(기본)=**앱에 위임** — 실제 깜빡임은 앱의 `DECSCUSR`(`CSI Ps SP q`)가 정하고(vim의 모드별 blink/steady 전환이 그대로 산다), 아무도 안 보내면 터미널 기본대로 깜빡인다. `false`=앱의 DECSCUSR blink 요청까지 **덮어** 커서를 고정(끈 사람이 모드 전환마다 깜빡임이 되살아나길 원하지 않으므로). 베이스는 Ghostty `cursor-style-blink`지만 그쪽은 `?bool`(`null`=무의견)이라 값이 있어도 DECSCUSR를 존중한다 — maru는 `bool`이라 "끔"의 의미를 우선했다. 오버레이(⌘F 찾기·⌘K 팔레트) 입력 caret은 이 설정과 무관하게 깜빡인다(텍스트 입력 caret 관용) |
| `cursor.blink-interval-ms` | 정수(100~10000) | `500` | 커서 깜빡임 **반주기**(밀리초) — on/off 각 단계 길이(500이면 0.5초 켜짐·0.5초 꺼짐). host frame-loop tick으로 환산(반올림, 최소 1틱)하므로 주사율을 바꿔도 실제 깜빡임 시간은 유지된다. `cursor.blink = false`면 이 값과 무관하게 안 깜빡인다. 범위 밖/비정수는 무시(기본 유지). Ghostty `cursor-blink-interval` 대응 |
| `cursor.blink-fade-ms` | 정수(0~1000) | `0` | 커서 깜빡임 **전환 페이드**(밀리초) — on↔off를 이 시간에 걸쳐 알파 램프로 부드럽게 잇는다(각 반주기 끝에서 커서가 서서히 사라지고 나타남). **기본 `0`이면 페이드 없이 즉각 on/off**(터미널·에디터 표준 — xterm은 `cursorOnTime` 600ms/`cursorOffTime` 300ms를 그냥 토글하고, VS Code `editor.cursorBlinking`도 기본이 `blink`이며 페이드는 `smooth`/`phase` opt-in이다). 값을 주면 그만큼 부드럽게 잇는 대신 커서가 완전히 켜져 있는 시간이 줄어 체감상 느리고 흐릿해진다. 반주기(`blink-interval-ms`)를 넘으면 반주기로 clamp된다(같으면 hold 없는 삼각파). host frame-loop tick으로 환산하므로 주사율(`render.frame-rate`)과 무관하게 같은 속도로 페이드한다. `cursor.blink = false`면 무관. |
| `cursor.color` | `#RRGGBB` | (없음) | 커서 칸 배경색을 테마와 **독립적으로** override(opt-in). 미지정이면 `theme.cursor`를 따른다. 형식 오류는 무시(미지정 유지) |
| `cursor.text` | `#RRGGBB` | (없음) | 반전 블록 커서 **위 glyph 색** override(opt-in). 미지정이면 기존 동작(메인 터미널은 배경색, 사이드바 caret은 사이드바 배경색)을 따른다. 형식 오류는 무시 |
| `cursor.unfocused` | `block`\|`hollow`\|`hidden` | `block` | 창이 **포커스를 잃었을 때** 커서. `block`(기본)=현행대로 채운 커서 유지, `hollow`=빈 사각형 테두리(외곽선 — 비활성 창임을 시각적으로, iTerm2/Terminal.app 관례), `hidden`=안 그림. 포커스 있으면 항상 `cursor.shape`대로. 그 외 값은 무시(기본 유지) |
| `window.padding-top` | 정수(0~256) | `4` | 셀 그리드와 pane 가장자리 사이 **위** 여백(논리 pt, DPI 스케일). 탭 바·split divider·pane 배경 등 chrome은 사이드바 경계/창 가장자리까지 꽉 차고 셀 그리드만 들인다. **터미널 pane과 파일 뷰(markdown·html·pdf)에 적용**되고, **브라우저 pane은 받지 않는다**(본문을 가장자리까지 채운다 — 브라우저 여백 설정 키는 없다). 0이면 셀이 가장자리에 붙음. 범위 밖/비정수는 무시(기본 유지) |
| `window.padding-right` | 정수(0~256) | `8` | 위와 같되 **오른쪽** 여백 |
| `window.padding-bottom` | 정수(0~256) | `4` | 위와 같되 **아래** 여백 |
| `window.padding-left` | 정수(0~256) | `8` | 위와 같되 **왼쪽** 여백 |
| `window.padding-x` | 정수(0~256) | `8` | **left+right alias** — `padding-left`·`padding-right`를 같은 값으로 동시에 설정(대칭 좌우 여백). 개별 키와 혼용 시 파일에서 **나중에 나온 줄이 우선**(예: `padding-x=10` 다음 `padding-left=20` → left=20, right=10). 범위 밖/비정수는 무시(기본 유지) |
| `window.padding-y` | 정수(0~256) | `4` | **top+bottom alias** — `padding-top`·`padding-bottom`을 같은 값으로 동시에 설정(대칭 상하 여백). 우선순위 규칙은 `padding-x`와 동일(나중 줄 우선) |
| `window.opacity` | 실수(0.0~1.0) | `1.0` | 창 **배경 투명도**(0=완전 투명, 1=불투명). **default 배경**(빈 영역·기본 배경 셀)에만 적용 — 명시적 배경색 셀(ANSI bg·OSC 11 배경 set·선택 하이라이트)과 글자·커서는 불투명 유지(iTerm2/Ghostty `background-opacity` 모델). `1`보다 작으면 metal layer/창이 비불투명이 돼 뒤(데스크톱·다른 창)가 비친다. 범위 밖/비실수는 무시(기본 유지) |
| `render.frame-rate` | 정수(30~120) | `60` | macOS 앱 frame-loop timer cadence(Hz). 기본 60Hz가 현재 권장값이다: 30Hz보다 hover/scroll 최대 지연을 낮추면서 idle wakeup 비용은 보수적이다. 120Hz는 ProMotion/고주사율 화면에서 반응성을 우선할 때 쓰는 opt-in 상한이다. 현재 구현은 실제 모니터 주사율을 자동 감지하거나 vblank에 동기화하지 않는 `NSTimer` 기반이라, 60Hz 화면에서 120으로 올려도 표시 이득은 제한적이고 wakeup/전력 비용만 늘 수 있다. 진짜 적응형 주사율은 CVDisplayLink/CADisplayLink 기반 frame pacing 후속이다 |
| `window.blur` | 정수(0~100) | `0` | 창 **뒤(데스크톱)** 배경 블러 반경(px). `0`=끔. 양수면 그 반경으로 창 뒤를 흐리게 한다("프로스트 글래스"). **`window.opacity < 1`일 때만 유효** — 불투명 창은 뒤가 안 비쳐 블러도 안 보이므로 무시한다(Ghostty `background-blur`와 같은 게이트). 블러는 GPU 렌더러가 아니라 **OS/컴포지터 창 속성**이다(어느 OS도 Metal로 backdrop을 못 읽는다): macOS는 `CGSSetWindowBackgroundBlurRadius`(Ghostty·Terminal.app과 동일한 비공개 CGS API), Windows는 `DwmSetWindowAttribute`(추후), Linux는 `_KDE_NET_WM_BLUR_BEHIND_REGION`/kde-blur(추후·컴포지터 의존 best-effort)로 적용. 유효 반경 정책은 Zig 단일 출처, 실제 OS 호출만 platform host가 한다 |
| `window.background-image` | 문자열(파일 경로) | (없음) | 터미널 **배경 이미지** PNG 경로. 설정하면 그 PNG를 디코드해 창 전체를 덮는 배경으로 셀 **뒤**에 그린다(**aspect-fill** — 종횡비 유지 cover, 넘치는 축은 가운데 crop). **default 배경 셀**(빈 영역)이 투명이라 이미지가 비치고, 명시적 배경색 셀·글자·커서는 그 위에 그려진다(`window.opacity`와 같은 레이어 모델). **PNG 전 변종**(palette·grayscale·1~16-bit·Adam7 — wuffs 디코더. JPEG 등 다른 포맷은 후속). 경로는 `~` 확장·상대경로 미지원(**절대경로** 권장). 못 읽거나 디코드 실패면 배경 없음(조용히 폴백) |
| `window.unfocused-dim` | 실수(0.0~1.0) | `0.0` | **비활성 split pane 디밍** — split이 여럿일 때 **활성이 아닌 pane**의 셀 색(전경·명시 배경·reverse)을 그 pane 배경색 쪽으로 이 비율만큼 보간해 흐리게 그려 활성 pane을 시각적으로 구분한다. `0`=끔(현행, 비활성 pane도 풀 밝기), `1`=완전히 배경색(글자 사라짐). 활성 pane은 항상 풀 밝기, split이 없으면(단일 pane) 무효. default 배경 셀(빈 영역)은 그대로(투명 유지). Ghostty `unfocused-split-opacity`(기본 0.7 불투명) 대응 — maru는 색공간 per-cell 보간, opt-in이라 기본 0.0. 범위 밖/비실수는 무시(기본 유지) |
| `window.quit-after-last-window-closed` | 불리언 | `true` | 마지막 일반 창을 닫으면 앱도 끝낼지. **앱 전체 설정**이다(한 창의 설정 화면에서 바꾸면 모든 창이 따른다. 앱이 켜진 채 config 파일을 외부에서 고쳤다면 Reload Config 로 반영한다 — 다른 키와 같다). `true`(기본)=지금처럼 앱 종료(실행 중 명령과 무관하게 종료 확인을 묻는다). `false`=macOS 관례처럼 앱이 Dock 에 남는다 — 마지막 창 닫기도 다른 창 닫기와 같아서 실행 중 명령·저장 안 한 편집·열린 웹 페이지가 있을 때만 묻고 **그 창의 셸을 끝낸다**(keep-alive 로 분리해 두지 않는다). 그때 저장되는 workspace 는 「창 0 개」라 **다음 실행·재열기는 빈 창**이다(저장된 창 배치가 비워진다). 창이 하나도 없을 때 Dock 아이콘 클릭·⌘N·전역 단축키 `show_window`/`toggle_window` 가 빈 새 창을 연다. ⌘Q·메뉴 Quit 은 이 값과 무관하게 앱을 끝낸다(창이 없으면 물을 곳이 없어 확인 없이 끝낸다). 셸이 정상 종료가 아니라 오류로 끊긴 마지막 창은 이 값과 무관하게 지금처럼 앱을 끝내 셸·레이아웃을 지킨다. workspace 복원이 불완전했던 실행은 저장 자체를 하지 않으므로, 그 실행에서 창을 닫으면 다음 실행에 닫은 세션 자리가 「종료됨」으로 보일 수 있다(비-마지막 창 닫기와 같다). quick 터미널은 창으로 세지 않는다. Ghostty `quit-after-last-window-closed` 와 같은 이름·뜻 |
| `split.divider-thickness` | 실수(0.0~16.0) | `1.0` | **split pane 경계선(divider) 두께**(논리 pt). `0`=divider를 안 그림(숨김). 렌더러가 이 pt를 device px로 환산(`× scale_milli/1000` — letter-spacing과 동형)해 divider strip 폭에만 쓴다. **폰트 크기와 무관한 고정 pt** — 옛 divider 동작(셀폭 ×15%)은 폰트를 키우면 비례해 굵어졌다. **커서 강조선**(bar/underline·hollow 외곽선, 셀 ~15%)과 `FocusOwner` border(`focus_accent`·theme border 두께)는 모두 이 값과 분리된다. 기본 `1.0`은 1x에서 1px·2x Retina에서 2px 헤어라인. 범위 밖/비실수는 무시(기본 유지) |
| `workspace.root` | 경로 | (없음) | 고정 시작 디렉터리(Ghostty `working-directory` 대응). 첫 창 + 상속이 꺼졌거나 상속할 cwd가 없을 때 폴백. 비어 있으면 maru cwd 상속(단 `/`면 `~`). `~`·`~/…`는 $HOME으로 확장. 아래 참조 |
| `workspace.tab-inherit-cwd` | `true`\|`false` | `true` | 새 워크스페이스 탭(`new_tab`)·새 Term(`new_term`)이 포커스 Term의 현재 cwd(OSC 7)를 상속할지. `false`면 `workspace.root`에서 연다(Ghostty `tab-inherit-working-directory`). 아래 참조 |
| `workspace.split-inherit-cwd` | `true`\|`false` | `true` | 새 분할(`split_*`, 팬)이 포커스 Term의 현재 cwd를 상속할지. `false`면 `workspace.root`에서 연다(Ghostty `split-inherit-working-directory`). 아래 참조 |
| `workspace.hold-on-startup-failure` | `true`\|`false` | `true` | 첫(유일) 셸이 시작 직후 **비정상 종료**해 usable 세션에 도달 못 하면 앱을 종료하지 않고 창을 유지(원인·복구 표시, ⏎로 재시작). 잘못된 `shell.command`/`shell.args`로 앱이 시작하자마자 꺼지던 것 방지. `false`면 기존처럼 종료(Terminal.app "shell 종료 시 닫기" 취향) |
| `workspace.restore` | `true`\|`false` | `true` | 앱을 다시 열 때 지난번 **정상 종료**한 창·탭·split·cwd 를 되살린다(명령 자동 실행 없음 — [workspace 복원 계획](plans/workspace-restore.md)). `false`면 복원하지 않고 **종료 시 저장도 하지 않는다** — 복원을 끈 채 저장하면 기본 단일 창이 저장 파일을 덮어써 다시 켰을 때 되살릴 레이아웃이 사라지기 때문이다. 앱 시작 때 한 번 읽으므로 실행 중 바꾸면 다음 실행부터 적용된다. 환경 변수 `MARU_NO_WORKSPACE_RESTORE`(테스트·스모크용)가 있으면 이 값과 무관하게 끈다. |
| `agent.claude-dangerous-mode` | `true`\|`false` | `true` | [컨트롤 허브](agent-control-hub.md)의 총괄이 띄우는 Claude 실행의 권한 확인 생략 기본값(총괄 대화와 「새 작업」은 따르지 않는다 — 아래 `agent.task-claude-dangerous-mode`). 끄면 provider 기본 승인 정책을 사용한다. 실행 중인 프로세스에는 소급 적용하지 않는다. |
| `agent.codex-dangerous-mode` | `true`\|`false` | `true` | 컨트롤 허브의 총괄이 띄우는 Codex 실행의 승인·샌드박스 우회 기본값(총괄 대화와 「새 작업」은 따르지 않는다 — 아래 `agent.task-codex-dangerous-mode`). 끄면 provider 기본 승인 정책을 사용한다. 실행 중인 프로세스에는 소급 적용하지 않는다. |
| `agent.lead-model` | `sonnet`·`opus`·`haiku`·`fable`·전체 모델 이름·`codex`·`codex/‹모델›` | (빈 값) | [총괄 대화](task-chief.md)를 무엇으로 돌리나. 빈 값은 Claude 소넷이다(작업이 모두 Codex 면 Codex 의 평소 모델). 총괄 화면의 이름 줄에 있는 단추가 여기에 적는다. 작업들의 모델은 건드리지 않는다 |
| `agent.lead-effort` | `low`·`medium`·`high`·`xhigh`·`max`(Codex 는 그 모델이 받는 단계) | (빈 값) | 총괄 대화의 effort. 빈 값은 그 AI 의 평소 설정이다. 총괄 화면의 단추가 여기에 적는다 |
| `agent.task-claude-model` | 모델 이름 | (빈 값) | Claude 로 새로 띄우는 [작업](task-list.md)의 모델(「새 작업」과 총괄이 띄우는 것 모두). 빈 값은 Claude 의 평소 모델이다. 이미 도는 작업에는 닿지 않는다. 총괄 화면의 모델 목록 끝에서 고른다 |
| `agent.task-codex-model` | 모델 이름 | (빈 값) | Codex 로 새로 띄우는 작업의 모델. 나머지는 위와 같다 |
| `agent.task-effort` | `low`·`medium`·`high`·`xhigh`·`max` 등 | (빈 값) | 새로 띄우는 작업의 effort. 그 AI 에 없는 단계면 평소 설정이다 |
| `agent.task-claude-dangerous-mode` | `true`\|`false` | `false` | [총괄 대화](task-chief.md)와 [작업](task-list.md)의 Claude 를 권한을 묻지 않고 켠다(`--dangerously-skip-permissions`). 새 작업·다시 시작·남은 폴더 이어 열기·총괄이 띄우는 작업 모두다. 끄면 Claude 의 평소 권한 설정을 따른다. 이미 도는 것에는 닿지 않는다 |
| `agent.task-codex-dangerous-mode` | `true`\|`false` | `false` | 위와 같고 Codex 의 승인과 샌드박스를 건너뛴다(`--dangerously-bypass-approvals-and-sandbox`) |
| `agent.follow-services` | `true`\|`false` | `true` | 에이전트가 읽은 Slack·Notion·Jira·GitHub 자리를 그 아이콘을 열 때 이어 보인다([서비스 화면](service-views.md)). 아이콘을 켠 서비스만이고, Chromium 엔진과 에이전트 훅이 있어야 한다. Slack 은 화면에 보인 채널을 읽은 것으로 친다 |
| `control.external-access` | `true`\|`false` | `false` | **외부 제어 허용** — Maru 창 밖에서 실행된 프로그램(launchd 서비스 등)이 Maru 를 제어하게 한다. 켜면 앱이 실행마다 새 토큰을 `~/Library/Application Support/maru/control-token`(0600)에 쓰고, 그 토큰을 `auth.external` 요청에 실은 연결은 Maru pane 안에서 보낸 요청과 같은 권한을 받는다([컨트롤 플레인 보안](control-plane-security.md) §8.11). 끄거나 앱을 정상 종료하면 파일을 지운다. 이 계정의 어떤 프로그램이든 토큰을 읽을 수 있다. 앱 전체 설정이다. |
| `session.keep-alive-after-quit` | `true`\|`false` | `true` | **영속 터미널 세션**(기본 켜짐) — 정상 GUI Quit 뒤에도 일반 Window의 terminal runtime을 `maru-sessiond`가 유지하고 재실행 시 같은 `host_id:runtime_id`에 재접속한다([전체 P4 종료 gate](persistent-session-host.md#p4--일반-window-default-readinessbackground-알림)). **기본값은 `true`다**(2026-09-03 전환). 끄려면 Workspace 설정 토글을 직접 바꾼다. 새 일반 Workspace/Term/split부터 토글 값을 적용하고 열린 Term은 process 사이로 이동하지 않는다. quick은 항상 in-process이고 Quit 때 종료된다. 현재 host 실패는 one-shot notice 뒤 local fallback하고 handle을 쓰지 않으며, P4 전에 persistent `not preserved` 상태를 추가한다. Workspace 설정에서 편집하고 모든 Window가 앱 전역 snapshot을 공유한다. global Reset은 `absent`를 absent로 유지하고 explicit valid/invalid intent는 기본값과 같아도 canonical bool override로 보존하며, row Reset/Backspace는 값·override·파일을 바꾸지 않고 Workspace 토글을 직접 바꾸라는 notice를 낸다. 사용자가 토글을 직접 바꿀 때만 true/false를 교체한다. 전환은 **첫 릴리스 전**에 했으므로 G3 이관 계약(materialize·exact predecessor 고정·롤백 왕복)은 **타지 않았다** — 그 계약은 「기본값이 바뀌기 전에 설치한 사용자」를 옮기기 위한 것인데 릴리스가 0개라 그런 사용자가 없었다. **출하 뒤에** 이 값을 다시 바꾼다면 그때는 G3 계약이 단일 출처다. 업데이트 호환성의 A runtime→B exact adapter attach는 이 기본값 전환과 별도로 검증한다. 외부 CLI(P5)와 자동 migration(U5) 전체는 opt-in 사용의 선결이 아니고 나머지 조건은 링크된 P4 gate가 단일 출처다 |
| `scrollback.lines` | 정수(0~100000) | `1000` | 가시 화면 위로 보관할 과거 줄 수. `0`이면 스크롤백 비활성(과거 줄 안 보관). 범위 밖/비정수는 무시(기본 유지) |
| `file-panel.external-link-target` | `in-app`\|`system` | `in-app` | Markdown/HTML 파일 패널에서 사용자가 직접 누른 `http(s)` 링크의 기본 열기 대상. `in-app`은 현재 창의 새 browser 탭(켠 서비스의 페이지면 그 [서비스 화면](service-views.md)), `system`은 macOS 기본 브라우저로 연다. 어느 설정이든 `⌘⇧`+클릭은 이번 한 번만 시스템 브라우저를 강제한다. fragment는 현재 문서에 남고 로컬 `.md`/`.html` 링크는 파일 Term으로 연다. 오른쪽 탐색기 도크의 자동 표시는 `file-panel.show-explorer-on-open` 설정을 따른다. |
| `file-panel.show-explorer-on-open` | `true`\|`false` | `false` | 파일을 새로 열거나 이미 열린 파일을 다시 활성화할 때 오른쪽 탐색기 도크를 자동 표시하고 접혀 있으면 펼친다. `false`면 도크의 현재 표시·접힘 상태를 유지한다. 파일은 설정과 관계없이 활성 pane의 파일 Term으로 열린다. Workspace 설정 화면에서 바꿀 수 있다. |
| `browser.engine` | `auto`\|`webkit`\|`chromium` | `auto` | 웹 브라우저 탭 엔진. `auto` 는 쓸 수 있으면 Chromium, 아니면 WebKit 이다 — 따로 설치하는 Chromium 엔진(`brew install ohah/maru/maru-chromium` — macOS 13 이상)이 있고 이 maru 와 버전이 맞으며, VoiceOver·스위치 제어·음성 명령이 꺼져 있으면 Chromium 이다(Chromium 탭은 아직 이 기능들로 쓸 수 없다). 설정 화면에서 이 줄의 값에 지금 도는 엔진이, 줄을 고르면 그 까닭이 보인다. `chromium` 은 설치가 있으면 늘 Chromium 이고, 없으면 안내 뒤 WebKit 으로 연다. macOS 11·12 에서는 설치를 찾지 않고 「macOS 13 이상」 안내 뒤 WebKit 으로 연다. `webkit` 은 늘 WebKit 이다. **maru 를 다시 시작해야 적용된다**(열린 탭이 엔진을 옮기며 로그인·입력을 잃지 않게 — 바꾸면 안내한다). 두 엔진은 로그인을 나누지 않아, 엔진이 바뀌면 웹사이트에 다시 로그인한다. 마크다운·파일 패널은 늘 WebKit 이다. 개발용 환경변수 `MARU_WEB_OSR_DIR`(sidecar 빌드 디렉터리)가 있으면 그것이 먼저다 |
| `browser.search-url` | URL(`%s` 하나) | `https://www.google.com/search?q=%s` | Chromium 브라우저 탭 우클릭 메뉴 「…에서 '…' 검색」이 여는 주소. `%s` 자리에 선택한 글을 퍼센트 인코딩해 넣고 새 탭으로 연다. 메뉴의 엔진 이름은 주소의 호스트로 정한다(Google·Bing·DuckDuckGo·NAVER 등은 그 이름, 그 밖은 호스트). `http`·`https` 이고 `%s` 가 꼭 하나여야 쓰고, 그 외 값이면 기본값을 쓴다 |
| `browser.agent-network-full` | `true`\|`false` | `true` | Chromium 탭의 네트워크 기록(`maru browser network`·`network-request`, MCP `browser_network_requests`·`browser_network_request` — 그 사이트의 `browser_network` 권한을 받은 에이전트, 에이전트가 연 탭은 묻지 않는다)을 **다** 보이는가(**사용자 결정 2026-11-16 뒤로 pane 은 탭에 닿는 순간 쿠키 권한을 포함한 모든 browser 권한을 묻지 않고 받는다 — 켜져 있으면 자격 증명 값도 보이고, 아래의 「묻는다」 는 그 전의 이력이다, [보안 §8.9](control-plane-security.md)**; 사용자 결정 2026-10-15 — 기본 켬): 헤더 값, 다른 사이트와 다른 사이트 iframe 의 요청(상태·헤더·크기·리다이렉트 대상). 단 `Cookie`·`Set-Cookie`·`Authorization`·`Proxy-Authorization` 값과 주소의 사용자 정보(`user:pass@` — `Location`·`Refresh`·`Content-Location`·`Link`·`Referer` 값 안의 주소도)는 켜져 있어도 그 에이전트가 그 탭에 그 사이트의 쿠키 권한(`browser_storage` — `maru browser get-cookies` 가 묻는다)도 받았을 때만 보인다 — 에이전트가 연 탭이어도(사용자 결정 2026-10-15 「쿠키 권한 있을 때만 보임」 — W9d① 적대 리뷰 3 회차 D1; 아니면 이름만). `false` 면 보수적인 투영 — 허락한 사이트(와 하위 도메인)가 아닌 곳의 요청은 주소·메서드·종류·시각만(상태·크기·리다이렉트 수 없음), 다른 사이트 iframe 의 요청은 수만, 헤더 값은 허용 목록(content-type·length·encoding, cache-control, etag, last-modified, expires, age, vary, accept*, sec-fetch-*, access-control-*, user-agent; Referer 는 출처만, Location 은 허락한 사이트가 보낸 응답에만 — 사용자 정보를 지운 주소)만 — 나머지는 이름만(쿠키·인증 헤더 포함), 주소의 사용자 정보는 지운다(꺼진 동안 sidecar 가 보내기 전에 덜어 낸다 — 켠 뒤에도 그때 적은 것은 덜어 낸 그대로다). 꺼져 있으면 둘이 더 좁아진다(W9d① 적대 리뷰 1·2 회차 — 사용자 결정 2026-10-15 은 켬 쪽을 그대로 두었다): 그 에이전트에게 권한이 없는 다른 탭(다른 에이전트에게만 허락된 탭 포함)이 같은 출처를 보이면(요청 때나 읽을 때) 그 출처의 서비스 워커 요청은 수만이고(그 탭의 요청일 수 있다), 에이전트가 연 탭을 사용자가 몰면(누름·키·주소창·뒤로) 그 탭의 어느 사이트든 권한이 몰기 전의 사이트로 곧 좁혀진다(다른 사이트는 다시 묻는다 — 켜진 동안 이미 몬 탭은 끄는 순간). 켜고 끄기와 무관하게, 허락한 사이트가 아닌 곳을 탭이 보이는 동안의 요청은 그 사이트로 돌아와도 수만이고, 그런 곳에서 시작해 리다이렉트로 돌아온 이동도 수만이다. 어느 쪽이든 앱 로그에 주소·헤더를 쓰지 않는다. 다시 읽기·설정 화면에서 바로 적용(앱 전역 하나 — 마지막으로 읽은 창의 값). 자세히는 [웹 OSR 계획 「W9d① 결정·구현」](plans/web-osr-backend.md) **W9d② 응답 본문도 같다**: 켜져 있으면 본문 권한(`browser_network_body` — `maru browser network-record --on` 이 묻는다)을 받은 에이전트가 다른 사이트의 응답 본문도 본다 — 단 그 사이트에서 쿠키·인증이 실린 응답의 본문은 그 사이트의 쿠키 권한도 있어야 한다(사용자 결정 UB1). 끄면 sidecar 가 덮이지 않는 호스트의 본문을 받지도 않고(`not_covered` — 리다이렉트 뒤 응답을 보낸 호스트로 가른다), 켜진 동안 받은 본문은 지운다(기록은 이어 간다). 꺼진 동안 적은 응답의 본문은 다시 켜도 꺼졌을 때처럼 보인다. **W9d③ 요청 막기**(`maru browser network-block`)도 이 설정을 따른다: 꺼지면 막기 결과의 서비스 워커 수(`sw_hits`·`sw_not_applied`·`not_applied_total`)를 숨기고 규칙 없는 탭과 서비스 워커를 나누는지는 참·거짓만 — 수가 그 탭들의 요청을 엿보는 길이 된다. **W9d④ 가짜 응답**(`maru browser network-mock`)도: 꺼지면 규칙마다·합계의 서비스 워커 수(`sw_not_mocked`·`not_mocked_total`)를 숨기고 그 페이지를 서비스 워커가 다스리는지(`page_controlled`)만 보인다. |
| `browser.download-ask` | `true`\|`false` | `false` | Chromium 브라우저 탭에서 받는 파일마다 저장할 곳을 묻는다(macOS 저장 창). 묻는 행·떠 있는 저장 창에는 `maru browser download --save [--path …]` 로 에이전트도 답할 수 있다(사용자 결정 2026-11-17 — 있는 파일은 덮어쓰지 않는다). `false` 면 `~/Downloads` 에 묻지 않고 받는다(같은 이름이면 「(1)」). 사용자가 누른 다운로드는 곧바로 저장 창이 뜨고(그 창이 맨 앞일 때 — 한 탭에는 한 번에 하나, 그 사이 누른 것은 보류. 그 탭이 앞에 없으면 1 초 뒤 다운로드 목록이 뜬다), 에이전트가 몬 다운로드(에이전트 탭이거나 에이전트의 동작 직후)도 사용자가 누른 것과 똑같이 묻는다(숨은 에이전트 탭이면 저장 창 대신 1 초 뒤 다운로드 목록이 뜨고 그 행의 「저장할 곳 고르기」 로 묻는다), 페이지가 스스로 시작한 다운로드는 다운로드 목록(⇧⌘J)에 보류했다가 「받기」를 누르면 묻는다. 끄면 실행될 수 있는 파일만 사람도 에이전트도 몰지 않았을 때 보류한다([보안 §8.9](control-plane-security.md)). 저장 창에서 있는 이름을 골라 「바꾸기」를 확인하면 그 파일에 덮어쓴다. 고른 폴더에 쓸 수 없으면 다시 묻는다. 결정을 기다리는 동안에도 Chromium 은 받아 두는데(프로필 안), 아무도 보지 않는 행(보류·저장 창이 뜨지 않은 것)이 받아 둔 양의 합이 4 GB 를 넘으면 가장 크게 받아 둔 행부터 멈춘다(다시 받으면 처음부터 — 묻기를 끈 모드의 보류 행도 같다). 바꾸면 다음 다운로드부터 적용된다(끄면 아직 저장 창이 뜨지 않은 묻는 다운로드는 보류로 돌아간다) |
| `scrollback.sticky-command` | 불리언 | `true` | sticky command — 스크롤백을 위로 올리면 지금 보이는 출력을 만든 **명령줄을 뷰포트 최상단에 고정** 표시(✓/✗ 종료상태 포함). OSC 133 semantic prompt 마커에 의존하므로 [셸 통합](configuration-shell.md)(zsh·bash·fish)이 켜진 세션에서만 동작하고, 마커가 없으면 그냥 안 뜬다. `false`면 끔 |
| `scroll.multiplier` | 실수(0.1~10.0) | `1.0` | 휠/트랙패드 **세로** 스크롤 속도 배수. `1.0`=OS 기본, `>1`=빠르게(예: `3`이면 한 틱에 3배 줄), `<1`=느리게. 가로(탭 바) 스크롤엔 적용 안 함. 배수는 maru 스크롤백뿐 아니라 **마우스 트래킹 앱(vim/tmux 등)에도 적용**된다(한 휠 틱이 더 많은 휠 이벤트로 전달 — Ghostty `mouse-scroll-multiplier`와 같은 동작). 범위 밖/비실수는 무시(기본 유지). `scrollback`(보관 줄 수)과 별개 |
| `bell.audible` | `true`\|`false` | `true` | BEL(0x07) 수신 시 시스템 소리(NSSound.beep)를 낼지. `false`면 음소거(코어 플래그는 정상 소비) |
| `bell.visual` | `true`\|`false` | `false` | BEL 수신 시 **화면을 잠깐 번쩍**이는 시각 벨. `true`면 활성 화면 위에 전경색 반투명 오버레이를 덮고 ~250ms 페이드아웃한다(소리를 못 듣는 환경 보조). `audible`과 독립이라 둘 다 켤 수 있다. 기본 `false`(현행 — 소리만) |
| `bell.dock-badge` | `true`\|`false` | `false` | BEL 수신 시 **창이 포커스 없을 때만** Dock 아이콘에 `●` 배지를 띄울지. `true`면 백그라운드에서 벨이 울리면 Dock에 배지가 뜨고 앱으로 돌아오면 사라진다(놓친 알림 표시 — Terminal.app/iTerm2 관례). 포커스 중이면 안 띄운다. 기본 `false` |
| `notifications.web` | `true`\|`false` | `true` | Chromium 브라우저 탭(`browser.engine = chromium`)의 웹 알림을 maru 알림(데스크톱 배너·인앱 알림 센터)으로 넘길지. 사이트가 알림 권한을 받은 뒤에만 넘어오고, 제목 앞에 사이트 출처가 붙는다. 알림을 누르면 그 탭으로 가고 페이지의 알림 `onclick` 이 불린다. `false`면 넘기지 않는다. 그 외 값은 무시 |
| `notifications.osc` | `true`\|`false` | `true` | 셸/TUI가 보낸 OSC 9(iTerm2)/777(rxvt) 데스크톱 알림을 띄울지. `false`면 OSC 알림을 무시한다(데스크톱 배너·인앱 알림 센터 둘 다). 세팅 GUI에서 `false`→`true`로 켜면 macOS 데스크톱 알림 권한 요청을 시도한다. 그 외 값은 무시 |
| `notifications.update-check` | `true`\|`false` | `true` | 새 버전이 나왔는지 앱 시작 시 1회 백그라운드로 확인해 인앱 알림으로 안내할지. 업그레이드를 자동 실행하지 않고 안내만 한다([배포·업데이트 전략](distribution.md)). 외부 요청(GitHub releases API)이라 끌 수 있다. 그 외 값은 무시 |
| `notifications.history-limit` | `8`~`512` | `64` | 인앱 알림 센터(종 아이콘 패널)에 보관할 최대 알림 수. 초과하면 가장 오래된 것부터 버린다. 범위 밖은 무시 |
| `text.ambiguous-width` | `narrow`\|`wide` | `narrow` | EAW Ambiguous 문자(동그란 번호 ① 등)의 셀 폭. 아래 참조 |
| `text.emoji-width` | `narrow`\|`wide` | `wide` | 이모지 표현(base+VS16·키캡 2️⃣ 등)의 셀 폭. 아래 참조 |
| `text.blink` | `true`\|`false` | `false` | SGR 5(blink) 글자를 실제로 깜빡일지. **기본 false** — 깜빡이는 콘텐츠는 접근성(WCAG 발작) 우려라 다수 터미널이 기본으로 끈다. 그 외 값은 무시 |
| `chrome.tab-style` | `connected`\|`underline`\|`pill` | `underline` | 활성 탭 룩(직교 축). `underline`(기본)=언더바만(미니멀, 배경 박스 없음), `connected`=터미널 본문색 cutout + 테마 accent 언더바(아래 본문과 이어짐), `pill`=lifted 회색으로 채운 둥근 캡슐 + 옅은 밝은 테두리(Warp식 떠 있는 pill, 포커스=fill 밝기). `theme.preset`(색)과는 직교. 자세히는 [Chrome 전략 §7](chrome-strategy.md) |
| `input.page-keys` | `passthrough`\|`scroll` | `scroll` | 메인 화면 PageUp/Down 동작. 아래 참조 |
| `input.shift-enter` | `newline`\|`native` | `newline` | Shift+Enter 인코딩. `newline`(기본)=Option+Enter와 같은 `\x1b\r`(멀티라인 줄바꿈). 아래 참조 |
| `input.ime-enter` | `newline`\|`commit-only` | `newline` | IME(한글 등) 조합 중 Enter. `newline`(기본)=확정+개행 한 번에(브라우저 동작). 아래 참조 |
| `input.url-click-modifier` | `command`\|`control`\|`alt`\|`shift` | `command` | 터미널 안 URL을 **클릭으로 열 때** 눌러야 하는 수식키(macOS `command`=Cmd). 수식키 없는 클릭은 텍스트 선택이라 URL 열기는 수식키로 구분(iTerm2/Ghostty 관례). hover 시 URL 밑줄·링크 커서도 같은 키에서만 뜬다. 판정은 Zig 단일 출처. 그 외 값은 무시(기본 유지) |
| `input.mouse-hide-while-typing` | `true`\|`false` | `false` | **타이핑(글자 입력) 중 마우스 커서를 숨김**. `true`면 글자를 입력할 때 커서가 사라지고, 마우스를 움직이면 다시 보인다(macOS `NSCursor.setHiddenUntilMouseMoves` — 복원 자동). 단축키(탭 전환 등)·화살표·기능키는 안 숨긴다. 기본 `false`(현행 — 안 숨김). Ghostty `mouse-hide-while-typing` 대응 |
| `input.option-as-meta` | `true`\|`false` | `true` | macOS **Option 키를 Meta(Alt)로** 쓸지. `true`(기본, 현행)면 Option+글자가 ESC-prefix meta 인코딩(예: Option+b→`\x1bb`)이라 셸/readline의 Alt 단축키(Alt+B 단어 이동 등)·tmux Meta가 동작한다. `false`면 Option-단독 글자를 macOS 입력기에 맡겨 **특수문자를 조합**한다(US 레이아웃 Option+b→`∫`, Option+e→´ dead key). Cmd/Ctrl 동반 Option은 어느 쪽이든 단축키/인코딩 경로로 간다. 좌/우 Option 구분은 안 한다(device-independent). macOS/iTerm2 기본(조합)과 달리 maru는 현행 보존 위해 `true` 기본 — 특수문자 입력이 필요하면 `false`. Ghostty `macos-option-as-alt` 대응 |
| `input.right-click` | `paste`\|`menu`\|`reporting` | `paste` | **터미널 본문 우클릭** 동작(트래킹 앱이 마우스를 캡처하지 **않을** 때). `paste`(기본)=클립보드 즉시 붙여넣기(PuTTY/X11식), `menu`=복사/붙여넣기 컨텍스트 메뉴(macOS Terminal.app·iTerm2 관례), `reporting`=아무 동작 없음(이전 동작 — 리포팅만). **트래킹 앱(DECSET 1000~1003 — vim/tmux 등)이 켜져 있으면 이 값과 무관하게 마우스 리포팅이 우선**한다(이 설정은 비-리포팅 폴백). 사이드바·탭 바 우클릭은 그대로 Rename/Pin 메뉴. 그 외 값은 무시(기본 유지) |
| `input.word-separators` | 문자열 | (빈 값) | **더블클릭 단어 선택**의 추가 구분자 — 이 문자들도 단어 경계가 된다(공백은 항상 경계). 기본 빈 값(현행 — 공백만 경계라 비공백 run 전체를 선택). 예: `/:.@`를 넣으면 더블클릭이 경로·URL 컴포넌트를 잘게 선택하고, 구분자 위를 더블클릭하면 그 1글자만 선택한다. UTF-8 단일 codepoint들(예: `│`)도 가능. **URL hover/클릭 감지는 영향 없음**(`:`·`/`가 URL을 쪼개면 안 되므로 선택만 본다). Ghostty `selection-word-chars` 대응 |
| `input.paste-protection` | `true`\|`false` | `true` | **붙여넣기 보호** — 개행(`\n`/`\r`)이나 bracketed paste 종료 마커(`ESC[201~` 인젝션)가 포함된 붙여넣기를 바로 PTY로 보내지 않고 **확인 모달**을 띄운다. 웹/문서에서 몰래 명령이 딸려온 클립보드가 붙여넣는 순간 실행되는 "copy/paste 공격"을 막는다. `false`면 확인 없이 즉시 붙여넣는다(개행이 있으면 셸에서 바로 실행될 수 있음). bracketed paste(DECSET 2004)를 켠 프로그램에서의 동작은 `input.bracketed-paste-is-safe`가 가른다. 확인 모달에서 [붙여넣기]를 고르면 그대로 진행, [취소]면 버린다. 위험 제어 바이트(NUL·BS·ESC·Ctrl+C 등) 제거는 이 설정과 무관하게 항상 적용된다(xterm/Ghostty 관례). 베이스: Ghostty `clipboard-paste-protection`. 범위 밖/비-bool은 무시(기본 유지). 단일 출처: [터미널 호환성/보안 정책](terminal-compatibility-policy.md) "Bracketed Paste" |
| `input.bracketed-paste-is-safe` | `true`\|`false` | `true` | **bracketed paste를 안전으로 볼지**. 실행 중 프로그램이 bracketed paste(DECSET 2004)를 켰으면(zsh/bash 등 대부분의 대화형 셸) 붙여넣기가 `ESC[200~`…`ESC[201~`로 감싸져 자동 실행되지 않으므로, `input.paste-protection`이 켜져 있어도 **확인을 생략**한다(평소 붙여넣기가 안 귀찮음). `false`면 bracketed paste도 개행 검사를 거쳐 확인한다. 어느 값이든 본문에 종료 마커(`ESC[201~`)가 섞이면 bracketed여도 **항상** 확인한다(괄호 조기 종료 인젝션은 신뢰하지 않음). 베이스: Ghostty `clipboard-paste-bracketed-safe`. 범위 밖/비-bool은 무시(기본 유지) |
| `input.link-detection` | `osc8-only`\|`web`\|`full` | `full` | 화면 텍스트의 **링크(URL·파일 경로) 자동 감지 범위**. `full`(기본)=추가 스킴(`file://`·`mailto:`·`ssh:` 등)과 절대(`/`)·홈(`~/`)·상대(`./` `../`)·bare(`src/foo.zig`) 경로까지 (config 수식키)+클릭으로 연다 — 클릭 시 파일 **존재를 확인**해 오탐을 막고(상대·bare는 OSC 7 cwd 기준 resolve), 종류에 따라 파일은 `URL(fileURLWithPath:)`·웹은 `URL(string:)`로 macOS가 연다. `web`=http(s)만(이전 동작). `osc8-only`=자동 감지 끔(프로그램이 OSC 8로 명시한 하이퍼링크만). OSC 8 명시 링크는 이 값과 무관하게 항상 동작한다. `:line:col` 접미는 인식하되 1차는 파일만 연다(에디터 줄 점프는 후속). 자세히는 [링크 감지](link-detection.md) |
| `input.link-open-target` | `auto`\|`in-app`\|`system` | `auto` | 터미널에서 연 **웹 링크(http/https)를 어디에 띄울지**. `auto`(기본)=현재 워크스페이스 탭에 **보이는 브라우저 패널**(`⌘⌥T`로 연 browser 탭)이 있으면 그 패널에서 열고, 없으면 시스템 기본 브라우저 — 브라우저를 안 쓰면 동작이 이전과 같다(회귀 없음). `in-app`=항상 인앱: 보이는 패널이 있으면 재사용하고 **없으면 새 browser 탭을 열어** 그곳에 띄운다. `system`=항상 시스템 기본 브라우저(이전 동작). `system` 이 아니면 아이콘을 켠 Slack·Notion·Jira·GitHub 의 링크는 그 [서비스 화면](service-views.md)에서 연다. 대상은 http(s) 리터럴만 — 지원 파일 경로 링크는 파일 Term으로 열리고 탐색기 자동 표시는 `file-panel.show-explorer-on-open`이 정한다. 지원하지 않는 파일 형식과 `mailto:`·`ssh://` 같은 비-HTTP 스킴은 이 값과 무관하게 기본 앱으로 연다. 파일 패널(Markdown/HTML) **문서 안의** 링크는 별도 설정 `file-panel.external-link-target`이 정한다(그쪽 `in-app`은 재사용 없이 늘 새 탭 — 문맥이 달라 분리). 자세히는 [링크 감지](link-detection.md) |
| `input.selection-clear-on-typing` | `true`\|`false` | `true` | **타이핑하면 터미널 텍스트 선택(하이라이트)을 해제**할지. `true`(기본)면 그 pane에 글자를 입력하는 순간 남아 있던 선택이 사라진다. `Esc`는 이 값과 무관하게 **항상** 해제한다("선택 취소"의 관용 키). `false`면 선택이 그대로 남는다 — 다만 그 경우 `⌘A`(전체 선택)로 만든 하이라이트는 다시 선택하거나 창 크기를 바꾸기 전까지 남는다. 타이핑 외에 **마우스 리포팅 중인 pane**(vim·tmux·Claude Code 등 DECSET 1000~1003을 켠 TUI)의 클릭·휠은 이 값과 무관하게 항상 해제한다 — 그 pane의 마우스는 앱이 소유하므로 선택을 지울 다른 방법이 없다. 베이스: Ghostty `selection-clear-on-typing`(기본 `true`). 그 외 값은 무시(기본 유지) |
| `osc52.read` | `deny`\|`allow` | `deny` | **OSC 52 클립보드 읽기**(`OSC 52 ; <Pc> ; ? ST` 쿼리) 정책. `deny`(기본)=응답하지 않음 — 원격/내부 프로그램이 로컬 클립보드를 **탈취하지 못하게** 한다(보안). `allow`=시스템 클립보드를 base64로 인코딩해 `OSC 52 ; <Pc> ; <base64> ST`로 프로그램(PTY)에 응답한다. 쓰기(OSC 52 set)는 별개로 기본 허용이다(이 설정은 읽기 전용). 클립보드가 16MB 초과면 응답하지 않음(폭주 방어). 그 외 값은 무시(기본 유지) |
| `keyhint.enabled` | `true`\|`false` | `true` | **단축키 힌트 HUD** — 모디파이어를 일정 시간 홀드하면 활성 pane(포커스된 패널) 우상단에 현재 바인딩된 단축키를 카테고리별 키캡으로 보여 준다. `false`면 홀드 감지 자체를 끈다. macOS Cmd 단독 홀드는 OS 충돌이 없어 기본 켬. 단축키가 적용되는 패널에 시각적으로 묶인다(`docs/keybind-hints.md`) |
| `keyhint.delay` | 숫자(0~5000) | `400` | 힌트 표시까지 모디파이어를 누르고 있어야 하는 시간(ms). 짧으면 빠른 `Cmd+T`에도 깜빡이고, 길면 반응이 굼뜨다. 다른 키를 누르면(=실제 단축키 실행) 표시 전이라도 취소된다. 범위 밖은 무시(기본 유지) |
| `keyhint.modifier` | `command`\|`control`\|`option` | `command` | 힌트를 띄우는 트리거 모디파이어(이 키 **단독 홀드**). 기본 `command`(⌘). 그 외 값은 무시(기본 유지) |
| `quick-terminal.height` | 숫자(0.1~1.0) | `0.45` | 가장자리에 수직인 '두께' 비율(화면 대비). `top`/`bottom`=높이, `left`/`right`=폭, `center`=세로 비율. 범위 밖/비숫자는 무시 |
| `quick-terminal.width` | 숫자(0~1.0) | `0`(=`height` 따라감) | **`center` 전용** 가로 비율(화면 대비). 기본 `0`은 **sentinel**로 `height`와 같게(정사각) — `0`을 직렬화→재파싱해도 diagnostic이 안 나게 range 하한을 `0`으로 둔다(`height`는 sentinel이 없어 `0.1~1.0`). `0`보다 크면 그 비율(아주 좁은 `0<x<0.1`도 forgiving 허용). `top`/`bottom`(전폭)·`left`/`right`(`height`로 두께)에선 무시. 범위 밖/비숫자는 무시 |
| `quick-terminal.auto-hide` | `true`\|`false` | `true` | 포커스 잃으면(다른 창/앱 클릭) 자동 숨김. `false`면 토글로만 |
| `quick-terminal.screen` | `main`\|`mouse` | `main` | 어느 화면에 띄울지(`mouse`=마우스가 있는 화면). 그 외 값은 무시 |
| `quick-terminal.position` | `top`\|`bottom`\|`left`\|`right`\|`center` | `top` | 어느 가장자리에서 슬라이드해 나올지. `center`=화면 중앙(세로=`height`·가로=`width`, 슬라이드 대신 페이드 인). 그 외 값은 무시 |
| `quick-terminal.chrome` | `full`\|`minimal` | `full` | 패널 chrome 수준. `minimal`=세로 사이드바·pane 탭 바 없이 터미널 그리드만(드롭다운 스크래치 터미널 모습). `full`=메인 창처럼 다 보임. 그 외 값은 무시. 메인 창엔 영향 없음(quick terminal 전용) |
| `quick-terminal.minimal-tabs` | `true`\|`false` | `false` | `chrome=minimal`일 때 탭(워크스페이스·pane Term) 생성 허용 여부. `false`(기본)=단일 스크래치 — `⌘T`/`⌘⇧T` 무동작(사이드바·탭 바가 없어 안 보이는 탭 생성을 막음; split `⌘D`은 divider로 보이므로 유지). `true`=탭 허용(`⌘1..9`/`⌘]`로 전환). 탭이 2개 이상이면 **우상단에 작은 탭 점 인디케이터**가 떠 활성 탭을 보여준다(워크스페이스가 여러 개면 워크스페이스, 아니면 활성 pane의 Term). `chrome=full`이면 이 값과 무관하게 탭이 항상 동작. 그 외 값은 무시 |
| `status-bar.show` | `true`\|`false` | `true` | 창 하단 **상태표시줄** 표시 여부. 바는 창 높이를 실제로 먹으므로 끄면 그만큼 터미널 행·도크·사이드바 뷰포트가 되돌아온다([상태표시줄](status-bar.md)). quick terminal은 이 값과 무관하게 항상 안 뜬다(chrome을 걷어낸 모드). 적용은 다음 프레임부터 — 재시작 불필요 |
| `editor.wrap` | `true`\|`false` | `false` | 네이티브 파일 편집기에서 본문 폭을 넘는 줄을 **다음 시각 행으로 접을지**([세로 축 매핑](native-editor-visual-mapping.md) §4). 접힌 행에는 줄 번호를 비운다(VSCode 관례). **기본 `false`** — 한동안 `true`였고 이유는 하나였다: 가로 스크롤이 없어 끄면 본문 폭에서 잘린 뒤를 볼 수단이 없었다. 그 조건이 해소돼(단일 편집기·비교 뷰 **양쪽**에 가로 스크롤이 붙었다) 2026-08-16 에 방침대로 되돌렸다. 덤으로 랩+비교의 좌우 어긋남이 기본 상태에서 사라진다(Vim 이 diff 에서 `nowrap` 을 전제하는 것과 같은 자리). 터미널에는 영향이 없다(그쪽 줄바꿈은 PTY 와 앱이 정한다). **설정 GUI 에도 뜬다** — 값이 렌더에 닿는 경로가 서면서 `hidden` 을 벗겼다 |
| `editor.max-columns` | `0`~`1000000` | `100000` | 네이티브 편집기에서 **가로로 볼 수 있는 최대 열**([설정](native-editor-ui.md) §9 · [시각 매핑](native-editor-visual-mapping.md) §4.1c). `0` = 무제한. 가장 긴 줄을 셀 때 여기서 멈추고 가로 위치의 상한이 `max_cols - 보이는 열`이므로 **이 값이 곧 갈 수 있는 끝**이다 — 그 너머 글자는 안 그려지고, 걸리면 **상태바가 알린다**(조용히 안 움직이면 버그로 읽힌다). **선례**: VSCode·Monaco 의 `editor.stopRenderingLineAfter`(기본 10,000)가 같은 자리이고 그쪽도 *"Rendering paused for long line for performance reasons"* 로 알린다(`-1` 이면 안 멈춘다 — 우리 `u32` 에서는 `0` 이 그 자리다). **기본 100,000 의 근거**: 이 저장소에서 편집기가 열 수 있는(UTF-8) 파일의 가장 긴 줄이 33,061자라 그 세 배이고 VSCode 기본의 열 배다. **비용이 이 값에 선형이다** — 여는 경로가 줄마다 여기까지 세고, 가로로 밀면 줄마다 여기까지 체크포인트를 세운다(실측: 560만 열 한 줄에서 각각 약 71ms 이므로 10만이면 1~2ms). 바꾸면 열려 있는 편집기에 **즉시 반영**된다 |
| `editor.tab-width` | `1`~`16` | `4` | 네이티브 파일 편집기에서 **탭 하나가 몇 칸인가**([설정](native-editor-ui.md) §9). 렌더의 탭스톱과 hit-test·마크 계산이 **같은 값**을 쓴다 — 갈리면 강조가 글자에서 밀린다. 기본 4는 VSCode·Zed와 같다. **상한 16의 근거**: 그 위는 한 탭이 화면 폭의 상당 부분을 먹어 본문이 안 보인다(VSCode는 상한을 안 두지만 그쪽은 워드랩·미니맵이 완충한다). 하한 1은 "탭을 한 칸으로"이고, 0은 탭스톱이 0이라 열이 안 늘어 뜻이 없다. 바꾸면 열려 있는 편집기에 **즉시 반영**되고 접힘은 펼쳐진다(탭 폭이 바뀌면 겹수가 달라져 어느 범위가 접혀 있었는지 대응되지 않는다 — 보던 줄은 지킨다) |
| `editor.cursor-shape` | `bar`\|`block`\|`underline` | `bar` | 네이티브 파일 편집기의 **커서(caret) 모양**. `bar`=폭 2px 막대(글자 **사이**에 선다), `block`=글자 한 칸을 채운다, `underline`=글자 밑에 두께 2px 밑선. **터미널 `cursor.shape`와 값 이름은 같지만 키는 따로다** — 그쪽은 *"앱이 `DECSCUSR`로 지정하지 않았을 때의 기본값"*이고 이쪽은 **그냥 그 모양**이다(편집기에는 모양을 지정할 앱이 없어 "기본값"과 "값"이 갈릴 자리가 없다). 키를 하나로 묶으면 터미널은 블록, 편집기는 막대로 쓰는 조합을 표현할 수 없다. **기본이 `bar`인 이유**(터미널 기본은 `block`): 터미널은 셀 격자 위에서 "어느 칸에 있는가"가 중요하고 편집기 커서는 글자 **사이**에 서기 때문이다 — VSCode·Zed·Vim insert 모드가 모두 막대다. `block`·`underline`은 **글자 폭을 덮는다**(한글·이모지는 두 칸). `block`이 선 칸의 글자는 **배경색으로** 그려진다 — 터미널이 커서 칸의 전경·배경을 맞바꾸는 것과 같고, 안 그러면 커서색 위에 원래 글자색이 남아 그 한 글자만 안 읽힌다. 깜빡임은 모양과 무관하게 기존 규칙을 따른다 |
| `editor.scroll-beyond-last-column` | `0`~`64` | `5` | 네이티브 파일 편집기에서 **가장 긴 줄 너머로 몇 열까지 더 밀 수 있는가**([시각 매핑](native-editor-visual-mapping.md) §4 「가로도 caret 을 따라간다」). **왜 필요한가**: caret 은 마지막 글자보다 **한 칸 뒤**에 서므로, 상한이 내용 폭이면 가장 긴 줄 끝에서 `⌘→` 를 눌렀을 때 글자 끝은 보이는데 **커서만 안 그려진다**. `0` 이면 그 옛 동작 그대로다. **기본 5 는 VSCode `editor.scrollBeyondLastColumn` 과 같은 값·같은 뜻**이고, 불리언이 아니라 열 수인 것도 그쪽을 따랐다 — 그쪽도 이 값을 가장 긴 줄 폭에 **더해** scroll width 를 만들므로 caret 뿐 아니라 **휠·가로 막대도** 그만큼 더 간다. 그래서 가장 긴 줄이 화면 폭에 가까우면(폭 − 이 값 이내) 이제 가로 막대가 뜬다. **랩(`editor.wrap = true`)이면 뜻이 없다** — 그때는 가로 축 자체가 없다. 비교 뷰는 좌우가 **각자** 자기 상한에 더한다. **상한 64 의 근거**: 좁게 뒀다 넓히는 것은 안전하고 그 반대는 남의 설정을 깨므로 되돌리기 쉬운 쪽으로 잡았다 |
| `editor.cursor-surrounding-lines` | `0`~`64` | `5` | 이동으로 caret 이 옮겨진 뒤 뷰가 따라갈 때 **caret 위·아래로 남겨 두는 줄 수**([시각 매핑](native-editor-visual-mapping.md) §4 「caret 여백」). `0` 이면 가장자리에 딱 붙는 옛 동작이다. **기본 5 의 근거는 관례가 그 값으로 수렴한다는 것**이다 — Vim `scrolloff` 는 표면상 `0` 이지만 **`defaults.vim` 이 5 로 켜므로** vimrc 없는 사용자가 실제로 받는 값이 5 이고, Helix `scrolloff` 도 5 다(Zed `vertical_scroll_margin` 은 3, VSCode `editor.cursorSurroundingLines` 와 Emacs `scroll-margin` 은 0). **걸리는 자리는 키보드 이동 뒤 노출뿐**이고 휠·막대 드래그는 안 건드린다 — VSCode 의 `cursorSurroundingLinesStyle` 기본값 `"default"` 와 Zed 의 *"with the keyboard"* 가 같은 선택이다. **화면 절반을 넘는 값은 절반으로 묶인다**(그래서 큰 값은 「늘 가운데」가 되며, Vim 에서 큰 `scrolloff` 가 그렇게 동작한다). 문서 끝에서는 여백 때문에 **문서 밖을 보여 주지 않는다**. 비교 뷰도 같은 값을 쓴다(좌우가 함께 구른다) |
| `editor.cursor-surrounding-columns` | `0`~`64` | `0` | 세로의 짝 — **caret 좌·우로 남겨 두는 열 수**. **기본이 `0` 인 이유는 「선례가 없다」이다**: 가로 여백을 가진 것은 Zed `horizontal_scroll_margin`(5) 하나인데 **그 문서가 「마우스 스크롤용」이라고 적어** 우리가 여는 자리(키보드 이동 뒤 노출)와 축이 다르고, Vim `sidescrolloff` 는 0 이며 VSCode·Emacs·Sublime 에는 그 설정이 아예 없다. 그래서 **값을 지어내지 않고 자리만 연다** — `0` 이면 이 설정이 생기기 전과 동작이 **완전히 같다**. **랩(`editor.wrap = true`)이면 뜻이 없다**(가로 축 자체가 없다). 비교 뷰는 §3.5 *"가로는 각자다"* 그대로 **caret 이 선 열만** 민다 |
| `editor.minimap` | `true`\|`false` | `true` | 네이티브 파일 편집기의 **미니맵**([시각 매핑](native-editor-visual-mapping.md) §6.1) — 본문 오른쪽·세로 막대 왼쪽에 문서의 «모양» 스트립(줄 하나 2px, 글자 하나 1px 의 색 블록)을 그린다. 문서가 스트립보다 길면 본문을 따라 **비례**로 굴러가고, 보이는 구간이 반투명 슬라이더로 선다. 클릭·드래그하면 그 줄이 화면 **가운데** 오게 굴린다. **기본 켬은 VS Code `minimap.enabled` 와 같다.** 비교 뷰·병합 화면에는 아직 없다(N5b). 바꾸면 열려 있는 편집기에 **즉시 반영**된다(본문 폭이 그만큼 늘거나 준다) |
| `editor.minimap-width` | `4`~`60` | `15` | 미니맵의 폭(**셀** — gutter·본문이 셀 격자라 px 로 두면 본문 끝이 셀 경계에서 안 끝난다). 기본 15 셀 ≈ 120px(8px 셀) 로 VS Code 의 기본 폭 120px 과 같다. 본문이 **40 열보다 좁아지면** 미니맵이 접혀 0px 이 된다(좁은 분할에서 본문보다 미니맵이 넓은 화면은 뜻이 없다). `editor.minimap = false` 면 뜻이 없다 |
| `editor.sticky-scroll` | `true`·`false` | `true` | **sticky scroll**([시각 매핑](native-editor-visual-mapping.md) §4.1i) — 스크롤하면 지금 화면 맨 위 줄이 속한 함수·클래스·블록의 머리줄을 본문 위쪽에 고정한다(바깥부터). 스코프는 심볼(언어 서버 → tree-sitter)에서, 없으면 접힘 범위에서 온다. VS Code `editor.stickyScroll.enabled` 와 같은 기본(켬) |
| `editor.sticky-scroll-max-lines` | `1`~`10` | `5` | 고정할 줄의 상한. 편집기 높이의 25% 도 넘지 않는다(VS Code `editor.stickyScroll.maxLineCount` 와 같은 기본) |
| `editor.render-line-highlight` | `none`\|`gutter`\|`line`\|`all` | `line` | **현재 줄 강조**([시각 매핑](native-editor-visual-mapping.md) §5.1b) — 커서가 선 행을 2px 테두리 상자로 두른다(VS Code 기본 테마의 모양). `line` 은 본문(선택이 전부 비었을 때만), `gutter` 는 줄 번호 칸(선택과 무관), `all` 은 둘 다. 커서가 여럿이면 전부. 줄 번호는 이 값과 무관하게 primary 커서의 줄이 더 밝다. VS Code `editor.renderLineHighlight` 와 같은 값·기본 |
| `editor.match-brackets` | `never`\|`near`\|`always` | `always` | **짝 괄호 강조**(§5.1b) — caret 에 닿은 괄호와 그 짝을 테두리 상자로 두른다(둘 다 닿으면 뒤의 괄호). `always` 는 닿은 괄호가 없으면 caret 을 품는 가장 안쪽 쌍을 두른다. 구문 트리가 있으면 문자열·주석 속 괄호는 세지 않는다. 포커스가 있는 편집기만. VS Code `editor.matchBrackets` 와 같은 값·기본 |
| `editor.guides-indentation` | `true`·`false` | `true` | **들여쓰기 안내선**([시각 매핑](native-editor-visual-mapping.md) §5.1c) — 들여쓰기 단계마다 1px 세로선. 간격은 **파일에서 추정한 들여쓰기 폭**이다(2 칸 파일이면 2 열마다 — VS Code `detectIndentation` 과 같은 규칙; 탭 파일은 `editor.tab-width`). 같은 추정이 편집의 들여쓰기 단위다(`Tab`·여러 줄 들여쓰기·Backspace 탭 스톱·Enter 의 한 단계·문서 포맷 options — [문서 모델](native-editor-document-model.md) §3.9a). 공백만인 줄은 위·아래 블록으로 잇는다. 랩된 줄은 첫 조각에만. VS Code `editor.guides.indentation` 과 같은 기본 |
| `editor.guides-highlight-active-indentation` | `true`·`false` | `true` | caret 이 든 블록의 안내선을 더 밝게(§5.1c). VS Code `editor.guides.highlightActiveIndentation` 과 같은 기본 |
| `editor.bracket-pair-colorization` | `true`·`false` | `true` | **괄호 쌍 색**([시각 매핑](native-editor-visual-mapping.md) §5.1d) — 짝 괄호를 바깥 쌍의 수(단계)마다 세 색으로 돌려 칠하고, 짝 없는 괄호는 빨갛게. 문자열·주석 속 괄호는 글자다. VS Code `editor.bracketPairColorization.enabled` 와 같은 기본 |
| `editor.bracket-pair-colorization-independent-pools` | `true`·`false` | `false` | 괄호 **종류마다** 단계를 따로 센다(`(` 안의 `[` 도 첫 단계 색). VS Code `editor.bracketPairColorization.independentColorPoolPerBracketType` 와 같은 기본 |
| `editor.render-whitespace` | `none`·`boundary`·`selection`·`trailing`·`all` | `selection` | **공백 표시**([시각 매핑](native-editor-visual-mapping.md) §5.1e) — 공백은 `·`, 탭은 `→` 로 옅게 보인다. `selection` 은 선택한 글 안만, `boundary` 는 단어 사이의 홀로 선 공백을 뺀 전부, `trailing` 은 줄 끝 공백만. VS Code `editor.renderWhitespace` 와 같은 기본 |
| `editor.diagnostics` | `true`·`false` | `true` | **진단 표시**([시각 매핑](native-editor-visual-mapping.md) §5.4) — 물결 밑줄·gutter 글리프(`✖`)·막대/미니맵 마커·`F8`/`⇧F8` 이동을 한꺼번에 켜고 끈다. 출처는 **언어 서버**(와 보조 서버)뿐이다 — 서버가 없는 문서는 진단이 없다(tree-sitter 구문 오류는 전처리기·방언을 몰라 거짓이 흔해 출처가 아니다, §5.4 「출처 결정」). 끄면 서버는 그대로 두고 표시만 끈다 |
| `editor.hover` | `true`·`false` | `true` | **호버 박스**([툴링](editor-surface-tooling.md) §8.2b) — 편집기 본문에서 포인터가 낱말 위에 머물면 그 자리를 덮는 서버 진단의 문장과 언어 서버의 hover 를 낱말 아래 상자로 낸다. 끄면 포인터 트리거만 꺼지고 `show_hover` 명령은 남는다 |
| `editor.hover-delay` | `0`~`5000` | `300` | 호버가 뜨기까지 포인터가 머무는 시간(ms). VS Code·Zed 기본 300 |
| `editor.parameter-hints` | `true`·`false` | `true` | **시그니처 힌트**([툴링](editor-surface-tooling.md) §8.2d) — `(`·`,` 같은 서버의 트리거 글자를 치면 활성 시그니처(매개변수 강조·설명)를 caret 아래 상자로 낸다. 끄면 타이핑 트리거만 꺼지고 `trigger_parameter_hints`(`⇧⌘Space`)는 남는다 |
| `editor.quick-suggestions` | `true`·`false` | `true` | **자동완성 팝업의 타이핑 트리거**([툴링](editor-surface-tooling.md) §8.2g) — 식별자 글자를 치면 언어 서버의 완성 목록을 낱말 아래에 낸다(`↑↓` 고르기·`Enter`/`Tab` 확정·`Esc`). 끄면 서버 트리거 글자(`.`)와 `trigger_suggest`(`⌃Space`·`⌥Esc`)만 남는다(VS Code `editor.quickSuggestions`) |
| `editor.format-on-save` | `true`·`false` | `true` | **저장 시 포맷**([툴링](editor-surface-tooling.md) §8.2r) — `⌘S` 가 언어 서버의 문서 포맷(`⇧⌥F` 와 같은 결과 — 되돌리기 하나)을 먼저 적용하고 저장한다. 그 언어에 외부 포매터가 정해지면(`editor.formatter.<언어>` — 저장소의 Prettier 설정 감지) 언어 서버 대신 그것이다(§8.2t). 서버가 포맷할 수 있을 때만(신뢰한 저장소에서 떠 있고 `documentFormattingProvider` 를 낸 서버) — 아니면 곧바로 저장한다. 응답이 1 초 안에 안 오면 포맷 없이 저장하고 알린다. 사용자의 `⌘S` 만 — 프로젝트 바꾸기·이름 바꾸기의 저장은 포맷하지 않는다. 기본 켬(2026-10-11 사용자 결정 — VS Code `editor.formatOnSave` 는 기본 끔, Zed `format_on_save` 는 켬) |
| `editor.code-actions-on-save` | 쉼표로 가른 LSP code action kind | (빈 값) | **저장 시 code action**([툴링](editor-surface-tooling.md) §8.2s) — `⌘S` 가 이 kind 들을 적힌 순서대로 언어 서버에 묻고(`source.organizeImports, source.fixAll` 등 — 그 아래 계층도 든다: `source.fixAll.eslint`) 그 문서에 적용한 뒤 포맷(`editor.format-on-save`)·저장한다. 다른 파일도 고치는 것은 건너뛴다. kind 마다 1 초 안에 안 오면 남은 것을 건너뛰고 저장한다. 빈 값은 끔 — 기본(2026-10-11 사용자 결정 — VS Code `editor.codeActionsOnSave`·Zed `code_actions_on_format` 도 기본 빈 값) |
| `editor.formatter.<언어>` | `auto`·`lsp`·`off`·`prettier`·`biome`·`oxfmt`·`ruff`·`black`·`rustfmt`·`zig-fmt`·`command: ‹명령›` | `auto` | **외부 포매터**([툴링](editor-surface-tooling.md) §8.2t) — `<언어>` 는 편집기 문법 이름이다 — `zig`·`json`·`markdown`·`javascript`·`typescript`·`tsx`·`c`·`cpp`·`python`·`go`·`rust`·`java`·`ruby`·`php`·`kotlin`·`bash`·`css`·`html`·`yaml`·`toml`·`xml`·`dtd`·`lua`·`dockerfile`·`make`·`swift`·`sql`·`dart`·`csharp`·`objc`·`scala`(VS Code 의 언어 ID 와 다른 것: Objective-C 는 `objc`, C# 은 `csharp`, Makefile 은 `make`). `auto` 는 저장소 설정을 감지한다: JS 계열은 문서에서 저장소 루트 사이의 Prettier·Biome·oxfmt 설정(둘 이상이면 고르지 않고 알린다), Python 은 포맷 설정이 있는 쪽(ruff·black), Rust·Zig 는 언어 서버가 포맷할 수 없을 때 rustfmt·zig fmt. 실행 파일은 저장소 안(`node_modules/.bin`·`.venv/bin`) 먼저, 없으면 PATH. `lsp` 는 언어 서버만, `off` 는 포맷하지 않음, 포매터 이름은 감지 없이 그것, `command: gofumpt -extra "{path}"` 처럼 적으면 그 명령(셸 없이 — 공백으로 가르고 큰따옴표로 묶으며 `{path}` 가 문서 경로; stdin 으로 본문을 받아 stdout 으로 낸다). `⌘S`(`editor.format-on-save`)와 `⇧⌥F` 둘 다 따른다. 외부 포매터는 **신뢰한 저장소에서만** 돈다. 세팅 화면에는 없다(이 파일에서) |
| `lsp.enabled` | `true`·`false` | `true` | **언어 서버 사용**([툴링](editor-surface-tooling.md) §8.2a). 파일을 열면 언어에 맞는 서버(`zls`·`clangd`·`rust-analyzer`·`gopls`·`sourcekit-lsp` 등 — 언어마다의 표는 툴링 §8.2a 「서버 찾기」)를 PATH(그다음 `/opt/homebrew/bin` 같은 통상 설치 위치)에서 찾아 **워크스페이스마다 한 번 묻고**(허용/거부를 앱 전체에 하나인 표 — `~/Library/Application Support/maru/lsp-trust` — 에 저장소의 실제 경로로 기억. 설정 파일 옆의 옛 `lsp-trust` 는 이관한다. git 저장소 밖 파일과 홈(dotfiles `.git`) 아래 파일은 묻지도 띄우지도 않는다) 실행한다. 없으면 상태바에 「‹서버› 없음 — 설치」가 뜨고 누르면 새 탭에 설치 명령을 입력만 한다(Enter 는 사용자). 서버의 진단은 `editor.diagnostics` 의 같은 자리에 선다. 끄면 찾지도 묻지도 않고, **떠 있는 서버를 내리고 그 진단을 걷는다**(신뢰 결정은 남는다 — 허용한 root 는 다시 켜면 묻지 않고 뜬다) |
| `lsp.shell-environment` | `true`·`false` | `true` | **언어 서버를 사용자 셸 환경으로 찾고 실행**([워크스페이스 신뢰 계획](plans/workspace-trust.md) WT3 — 툴링 §8.1). 켜면 로그인 셸을 한 번 띄워(`-l -i -c` — `.zprofile`·`.zshrc` 를 실행한다, 홈에서, 터미널 없이, 10 초 시한) 그 환경을 담고 서버를 그 PATH 로 찾아 그 환경으로 띄운다 — Finder 로 띄운 앱도 `~/.cargo/bin`·nvm 아래 서버를 찾는다. 담는 동안 상태바는 「‹서버›: 셸 환경 읽는 중」이고, 못 읽으면(시한·셸이 아무것도 안 남김) 앱 환경으로 대신하고 서버를 못 찾았을 때 「‹서버› 없음 — 셸 환경을 못 읽음(다시 읽기)」. 넘기지 않는 것: 터미널 세션 변수(`TERM`·`TMUX` 등)·셸 상태 변수(`PWD`·`SHLVL` 등)·`MARU_` 로 시작하는 이름. macOS 12.3 미만(`env -0` 이 없다)과 nushell 등 지원하지 않는 셸은 조용히 앱 환경을 쓴다. 셸 설정을 고쳤으면 팔레트 「Language Server: Reload Shell Environment」(다시 읽어도 못 읽으면 상태바는 「없음 — 셸 환경을 못 읽음(설치)」이고 누르면 설치 명령을 입력한다; 앞서 담은 셸 환경은 실패해도 그대로 쓰고, 원인은 앱 로그에 남는다). 끄면 셸을 띄우지 않고 앱 환경(위 변수를 뺀 것) + 통상 설치 위치로 찾는다 |
| `lsp.environment-exclude` | 쉼표로 가른 이름 | (빈 값) | **언어 서버에 넘기지 않을 환경 변수**([워크스페이스 신뢰 계획](plans/workspace-trust.md) WT5b-1). 이름 끝의 `*` 만 접두로 본다(`AWS_*, GITHUB_TOKEN, NPM_TOKEN`) — 그 밖의 글롭은 없고, `*` 하나는 모든 변수다. 셸 환경이든 앱 환경(스위치 끔·못 읽음)이든 서버를 띄울 때 거른다 — 바꿔도 셸을 다시 읽지 않고, **이미 떠 있는 서버는 다음에 띄울 때부터** 새 목록을 따른다. 서버 찾기(PATH)에는 쓰지 않는다. 앱 전체에 하나다(창마다 다르게 둘 수 없다). 세팅 화면의 편집 칸은 128 바이트다 — 그보다 긴 목록은 편집에 들이지 않고 「설정 파일에서 고치세요」라고 알리며, 치다가 넘치면 넘친 글자를 버리고 같은 말을 한다(잘린 채 저장되면 뒤쪽 이름이 서버로 간다; 다른 텍스트 행도 같다 — [config-gui](config-gui.md) §6.2). 무엇이 넘어가는지는 팔레트 「Language Server: Show Environment Variable Names」(이름만 — 값은 보이지 않는다; 이 목록에 걸린 이름은 「제외됨」) |
| `lsp.repository-environment` | `true`·`false` | `true` | **신뢰한 저장소의 언어 서버를 그 저장소의 셸 환경으로**([워크스페이스 신뢰 계획](plans/workspace-trust.md) WT5b-2). 켜면 신뢰한 저장소의 서버를 처음 띄울 때 로그인 셸을 한 번 더 띄워 **그 저장소 루트로 `cd`** 시킨 환경을 담는다 — 셸 설정에 건 훅(direnv·mise·nix·devbox·conda·nvm 등)이 그 저장소의 터미널과 똑같이 적용되고, 홈 환경(`lsp.shell-environment`)에서 못 찾은 서버도 그 환경의 PATH 로 찾는다. 훅은 `cd` 로 깨어나야 한다 — zsh(chpwd)·fish(PWD)는 되고, bash 의 direnv 훅은 프롬프트에서만 돌아 안 깨어난다. 읽는 동안 상태바는 「셸 환경 읽는 중」이고, 못 읽으면(시한·`cd` 실패·경로에 `'`·`\`·`!`·제어 문자) 홈 환경으로 대신한다(원인은 앱 로그). 저장소마다 한 번 읽어 담아 두고, 「Language Server: Reload Shell Environment」가 함께 다시 읽는다; 떠 있는 서버는 다음에 띄울 때부터 새 환경이다. 신뢰 전 저장소는 늘 홈 환경이다(그 저장소의 훅을 돌리지 않는다). `lsp.shell-environment` 를 끄면 쓰지 않는다. 기본이 켜짐이다(2026-10-11) |
| `sidebar.view` | `tasks`\|`workspaces` | `tasks` | 사이드바가 보이는 것 — 에이전트 [작업 목록](task-list.md) 또는 워크스페이스 카드. 사이드바 위의 탭이나 ⌘⇧L 로 바꾸면 이 키에 남는다(다음에 켤 때도 그 화면) |
| `sidebar.show-branch` | `true`\|`false` | `true` | 세로 사이드바 세션 카드에 git 브랜치명을 표시할지. 카드 이름줄은 식별용이라 항상 표시. 그 외 값은 무시. 사이드바 헤더 **view options(⚙) 메뉴**에서 토글하면 이 키에 양방향 반영(앱→config 파일 atomic write, 주석 보존) |
| `sidebar.show-folder` | `true`\|`false` | `true` | 위와 같되 폴더(cwd) 경로 줄(cwd가 git repo 안일 때만). 마찬가지로 view options(⚙) 메뉴에서 토글·양방향 |
| `sidebar.agent-hooks` | `true`\|`false` | `true` | provider 훅(claude `settings.json`, codex `hooks.json`)을 설치해 에이전트 **상태·알림**을 훅에서 받는다 — 켜면 그 터미널은 화면·OSC를 읽는 관측 모드를 쓰지 않는다([agent-hooks.md](agent-hooks.md) §1: 두 모드는 섞이지 않는다). **끄면 지운다** — 켜고 끄기가 한 쌍이라 되돌릴 수 있다. 지우는 것은 우리 표식(`MARU_HOOK_V3`)이 붙은 항목뿐이고, codex 는 `config.toml` 의 신뢰 블록도 함께 거둔다(우리 표식이 붙은 것만 — 사용자가 직접 승인한 항목은 건드리지 않는다). 우리가 넣은 항목은 커맨드 안의 표식으로 식별되고, 표식이 없는 사용자 항목은 순서까지 보존한다. 옛 상태줄 훅(`sidebar.agent-transcript-hook`)은 **없어졌다** — 그것이 하던 일(세션 신원 하나)이 `SessionStart`의 부분집합이라, 사용자 `statusLine`을 감싸던 침습을 지웠다([agent-hooks.md](agent-hooks.md) §5). 앱은 시작할 때 그 설치물을 거두기만 한다. **기본이 켜짐이다**(2026-08-22) — 비용을 재고(훅 1회 10.39 ms, 스크립트 몫은 측정 한계 아래) 양 provider 대화형에서 배지·알림이 실제로 도는 것을 확인한 뒤 전환했다. ⚠️ 켜면 **사용자의 provider 설정 파일을 고친다**. 끄면 되돌아간다. ⚠️ codex 의 오류 턴은 미검증이라(`StopFailure` 가 없다) 그때 배지가 안 풀릴 수 있고, 그러면 이 키를 끄는 것이 즉시 회피책이다 |
| `sidebar.slack` | `true`\|`false` | `false` | 사이드바 위 아이콘 줄에 Slack 아이콘을 둔다. 누르면 Slack 만의 브라우저 화면으로 가고 다시 누르면 돌아온다. 워크스페이스 목록에는 나오지 않는다([서비스 화면](service-views.md)) |
| `sidebar.notion` | `true`\|`false` | `false` | 위와 같고 Notion 이다 |
| `sidebar.jira` | `이름.atlassian.net` | (빈 값) | 위와 같고 Jira 다. 회사 주소를 적는 것이 켜는 것이다. 그 모양이 아니면 아이콘이 서지 않는다 |
| `sidebar.github` | `true`\|`false` | `false` | 위와 같고 GitHub(github.com)다 |
| `sidebar.fold-for-services` | `true`\|`false` | `true` | 위 네 화면을 보는 동안 사이드바를 접는다. 워크스페이스로 돌아오면 다시 편다. 이미 접어 둔 사이드바는 그대로 둔다([서비스 화면](service-views.md)) |
| `sidebar.width` | 정수(120~480) | `180` | 세로 사이드바 폭(논리 pt, DPI 스케일). 사이드바 우측 경계를 드래그하면 이 키에 양방향 반영(드래그 종료 시 앱→config 파일 atomic write, 주석 보존). 범위 밖/비정수는 무시(기본 유지). 런타임은 헤더 아이콘(신호등·⚙·켠 [서비스 아이콘](service-views.md) 등)이 겹치지 않게 폰트 크기에 비례한 **동적 하한**으로 다시 끌어올릴 수 있어, 작은 값을 저장해도 실제 폭은 그 하한 이상이 된다 |
| `term` | 문자열 | `xterm-maru` | 셸에 줄 `$TERM`(컴파일 실패 시 `xterm-256color` 폴백). 아래 참조 |
| `term-program` | 문자열 | `maru` | 셸에 줄 `$TERM_PROGRAM`. **기본은 자기 이름**이다. 여러 TUI 가 기능을 이 값의 **화이트리스트**로 켜는데(OSC 8 하이퍼링크·데스크톱 알림) `maru` 는 그 명단에 없어 조용히 꺼진다. **바꾸면 위장이고 대가가 있다** — 아래 참조. 빈 값은 `maru` 로 떨어진다 |
| `shell-integration.ssh` | `true`\|`false` | `false` | 평범한 `ssh`를 `maru ssh`로 라우팅해 원격에 `xterm-maru` terminfo를 전파할지(opt-in). 기본 off(다운그레이드로 원격 안 깨짐). [셸 통합 ssh 라우팅](configuration-shell.md#셸-통합-ssh-라우팅-shell-integrationssh) 참조 |
| `ssh.server-alive-interval` | 정수(0~3600) | `15` | `maru ssh` 세션에 붙일 `ServerAliveInterval`(초). `server-alive-count-max`와 곱해 **45초 안에** 죽은 연결을 감지한다. **`0`이면 `-o`를 아예 안 붙인다** — ssh는 커맨드라인 `-o`가 설정 파일보다 우선이라, 값을 고정해 붙이면 사용자 `~/.ssh/config`의 `ServerAlive*`를 말없이 덮기 때문이다. 평범한 `ssh`는 건드리지 않는다. [끊김 감지와 재접속](configuration-shell.md#maru-ssh-끊김-감지와-재접속-ssh) 참조 |
| `ssh.server-alive-count-max` | 정수(1~10) | `3` | 응답 없는 keepalive를 몇 번까지 견딜지(`ServerAliveCountMax`). `server-alive-interval`이 `0`이면 안 쓰인다. 하한이 1인 이유는 ssh에서 0이 "즉시 끊어라"라 오작동에 가깝기 때문이다 |
| `ssh.reconnect` | `true`\|`false` | `true` | `maru ssh` 세션이 끊기면(ssh exit 255) 자동으로 다시 붙을지. 1→2→4→8→16→30초 백오프, 대기 중 Enter로 즉시·Ctrl-C로 중단. 원격 command를 붙인 호출(`maru ssh host ls`)과 한 번도 붙지 못한 호스트는 대상이 아니다. **재접속은 새 세션이다** — SSH에 재개가 없어 끊긴 시점의 원격 셸은 돌아오지 않는다. 그 새 세션이 어디서 시작하는지는 `ssh.reconnect-resume`이 정한다 |
| `ssh.reconnect-resume` | `true`\|`false` | `true` | `maru ssh`가 다시 붙을 때 끊기기 전 자리로 돌아갈지. tmux 안이었으면 그 세션, Claude Code·Codex가 돌고 있었으면 그 대화, 아니면 그 폴더다. 서버의 `~/.cache/maru/ssh-resume/`에 작은 파일을 적는다. `false`면 홈 폴더의 새 셸로 붙는다. `ssh.reconnect`가 `false`면 쓰이지 않는다. 새로 여는 `maru ssh`부터 적용된다. [규칙과 한계](ssh-integration.md#11-재접속하면-끊기기-전-자리로-maru-ssh) 참조 |
| `env.<KEY>` | 문자열 | (없음) | 새 셸에 주입할 환경변수(`env.EDITOR = nvim`처럼 여러 줄). 부모 상속 env + maru override(TERM 등) **위에 upsert** — 같은 KEY면 덮어쓰고 없으면 추가("부모 + 사용자"). 단 control-plane selector `MARU_PANE_ID`는 spawn 값이 최종 우선한다. 값은 양끝만 trim(내부 공백 보존), 빈 값 허용. 빈 KEY(`env. =`)는 무시. 새로 여는 셸에만 적용(reload는 기존 셸 env 안 바꿈). 아래 참조 |
| `shell.command` | 경로 | (없음) | 대화형 셸 실행 파일 경로(절대경로). 비어 있으면(기본) `$MARU_INTERACTIVE_SHELL`→`$SHELL`→`/bin/sh` 순으로 자동 결정(현행). 새로 여는 셸에만 적용. 아래 참조 |
| `shell.args` | 문자열 | POSIX `-i` / **Windows 없음** | 셸 인자(argv, command 제외). 공백으로 토큰 분리(`shell.args = -i -l`). 따옴표 미지원. 빈 값(`shell.args =`)이면 인자 없음. **기본값이 OS 마다 다르다** — POSIX 의 `/bin/sh` 는 `-i` 가 있어야 대화형으로 서지만 Windows 의 pwsh·cmd 는 콘솔에 붙는 순간 이미 대화형이고, PowerShell 5.1 은 `-i` 를 `-InputFormat` 축약으로 읽어 **셸이 안 뜬다**. 아래 참조 |
| `shell.windows-shell` | `pwsh`\|`powershell`\|`cmd` | `pwsh` | **Windows 전용.** 설정 GUI 에는 노출하지 않는다(파일 전용). 기본으로 띄울 셸 **종류**. `shell.command` 가 비어 있을 때만 본다(명시 경로가 더 구체적이라 그쪽이 이긴다). `pwsh` 는 **PowerShell 7** 을 먼저, `powershell` 은 **Windows PowerShell 5.1** 을 먼저 보고, 없으면 서로에게 내려간다(고정이 아니라 **선호** — 고정하려면 `shell.command` 로 경로를 못 박는다). `cmd` 는 `cmd.exe` 를 곧장 쓴다. **둘을 가르는 이유**는 5.1 과 7 이 같은 셸의 버전 차이가 아니라 **매개변수 집합이 다른 별개 프로그램**이기 때문이다(실측: `-i` 를 5.1 은 `-InputFormat` 축약으로 읽고 값을 요구해 안 뜬다). 경로가 아니라 종류를 고르는 이유는 실제 경로가 기기마다 다르기 때문이다. 다른 OS 에서는 읽히되 쓰이지 않는다(dotfiles 공유 시 diagnostic 이 안 뜨게). 아래 참조 |
| `keybind` | `<조합> = <action>` | (없음) | 여러 줄 가능. 아래 참조 |


### `term-program` 과 「속일 것인가」

maru 는 자식 셸에 **`TERM_PROGRAM=maru`** 를 준다 — 자기 이름을 말한다. 그런데 여러 TUI 가 기능을
이 값의 **화이트리스트**로 켠다.

| 기능 | 판정하는 곳 | 통과하는 이름 |
|---|---|---|
| OSC 8 하이퍼링크 | node `supports-hyperlinks` | `iTerm.app`·`WezTerm`·`vscode`·`ghostty`·`zed`·`Orca` |
| 데스크톱 알림 | Claude Code·Codex 자체 | `kitty`·`ghostty`·`wezterm` |

`maru` 는 어느 쪽에도 없다. **한때 `ghostty` 로 위장했고, 대가를 치렀다**(2026-09-08 실측):
`terminal-browser` 가 그 값을 보고 **AppleScript 로 진짜 Ghostty 앱을 조작하려 들었다** — 설치돼
있으면 엉뚱한 창이 반응하고, 없으면 pane 열기가 실패했다. 화이트리스트를 「**능력**」으로 쓰는 앱과
「**신원**」으로 쓰는 앱이 섞여 있고, 어느 쪽인지 미리 알 수 없다.

그래서 **기본은 참말**이고, 잃는 기능은 가능한 곳에서 **능력만 따로 알린다**:

- **하이퍼링크는 이미 켜져 있다** — maru 가 `FORCE_HYPERLINK=1` 을 준다. 이것은 *"나는 ghostty다"*
  가 아니라 *"나는 OSC 8 을 지원한다"* 는 **참말**이라 위장이 아니다. 끄려면 `env.FORCE_HYPERLINK = 0`.
- **알림은 방법이 없다** — 앱이 질의를 지원하지 않는다. 앱 설정(claude `settings.json`·codex
  `config.toml`)에서 채널을 명시하면 되찾을 수 있다.

그래도 위장이 필요하면 **이 설정이 탈출구**다.

```
term-program = ghostty
```

바꾸는 순간 **위 사고가 다시 가능해진다** — 그 값을 「신원」으로 읽는 앱이 실제로 그 앱을 조작하려
든다. maru 는 XTVERSION(`CSI > q`)에는 여전히 `maru` 라고 답하므로, 둘을 다 보는 앱에는 앞뒤가
맞지 않는 상태가 된다.

## 검증 동작 (forgiving)

한 줄의 오타가 전체 설정을 깨지 않게, **치명적 오류는 메모리 부족뿐**이다. 그 외는 모두 해당
필드의 기본값을 유지하고 diagnostic(무시된 줄 번호 + 이유)으로 남긴다:

- 알 수 없는 key → 무시.
- `=` 없는 줄 → 무시.
- `font.size`가 숫자가 아니거나 1~512 밖 → 기본 14 유지.
- `font.line-height`가 숫자가 아니거나 0.5~3.0 밖 → 기본 1.0 유지.
- `font.letter-spacing`이 숫자가 아니거나 -8~32 밖 → 기본 0.0 유지(음수는 허용).
- `cursor.shape`/`cursor.blink`가 허용 값이 아님 → 기본 유지.
- 색이 `#RRGGBB` 형식이 아님 → 기본 색 유지.

무시된 줄은 **앱 로그**에 경고로 남는다 — Dock·Finder 로 띄웠으면 `<cache>/maru/app.log`(`$XDG_CACHE_HOME`, 없으면
`~/.cache`), 터미널에서 띄웠으면 stderr 다. `MARU_DEBUG` 와 무관하다. 형식은 ``config line N `키`: 이유`` 이고
(`=` 가 없는 줄, 그리고 `=` 왼쪽이 키 모양이 아닌 줄 — 토큰을 잘못 붙여 넣은 줄처럼 — 은 키를 찍지 않고 `config line N: 이유`. 키 모양은 `[A-Za-z0-9._-]` 글자로 된 96 자 이하에 점으로 나눈 조각이 32 자 이하이고, 점이 없으면 소문자로 시작해 소문자·`-`·`_` 만 쓰는 32 자 이하인 것이다 — 그래야 비밀값이 로그에 남지 않으면서 `term`·`term-program` 같은 점 없는 키와 `font-size`·`keybinds` 같은 점 없는 오타는 보인다), **시작할 때와 메뉴의 Reload Config 때 모두** 찍는다. reload 는
`config reloaded: diagnostics=N` 한 줄을 덧붙여 진단이 0 이어도 반영됐음을 남긴다. config 는 창마다 읽으므로(앱 시작 때 창마다, `behavior.auto-reload` 가 파일 변경을 알리면 창 전부와 퀵 터미널마다) **같은 사건을 여러 창이 연달아 보고하면 2 초 안에 한 번만** 찍는다 — 보고가 같다는 것은 진단·읽기 상태뿐 아니라 **파일 내용**과 **사용자가 고른 reload(메뉴)인가**까지 같다는 뜻이라, 자동 다시 읽기 직후 누른 메뉴 Reload 나 2 초 안의 다른 저장은 각자 찍힌다. 파일이 있는데 못 읽거나 1 MiB 를
넘으면, **시작할 때는** `config file unreadable|oversize (startup) — using defaults` 가 남고 모든 설정이 기본값이다. **실행 중
다시 읽을 때**(Reload Config·자동 다시 읽기)는 지금 설정을 그대로 두고 `config file unreadable|oversize (reload) — keeping
current settings` 를 남긴다 — 일시적인 읽기 오류(권한·내려받지 않은 iCloud 파일)로 설정을 통째로 잃지 않고, 모든 창이 같은
설정에 남는다. 파일을 **지운** 경우는 다르다 — 기본값으로 다시 읽는다.
단일 출처는 `app_session/settings.zig` 의 `logConfigDiagnostics` 다. (값 의미 검증은
`appearance.resolve`와 `appearance.parseHexColor` 단일 출처를 재사용하므로, 로더가 통과시킨 값은
resolve 단계에서 다시 실패하지 않는다.)

## 구현 경계

- **순수 파서** `config.parseConfig`(`src/config/loader.zig`)는 파일시스템 없이 텍스트 →
  `theme.Config`로 파싱한다(단위 테스트로 고정, Linux CI 포함). I/O 래퍼 `config.loadConfigDefault`
  /`loadConfigFile`이 경로 해석과 파일 읽기를 감싼다.
- **소유권**: 파싱된 문자열(`font.family`)은 `Parsed.arena`가 소유한다. `appearance.resolve`가 그
  family 슬라이스를 빌리므로(복사 안 함), 호출자(app session)는 `Parsed`를 세션 동안 보관하고
  종료 시 `deinit`한다. 색은 resolve가 `Rgb` 값으로 변환하므로 수명 의존이 없다.
- app session은 시작 시 `config.loadConfigDefault(io, allocator)`로 로드해 `resolveAppearance`에
  넘긴다. resolve가 (방어적으로) 실패하면 기본 appearance로 떨어진다.

## 범위와 후속

appearance(폰트/테마/커서)·키바인딩(파싱과 app action 실행 — `AppSession.dispatchAppAction`)·동작 토글
(`input.paste-protection` 등)·terminal 입력 remap(`<조합> → 바이트` 매크로, `TerminalBinding`)·메뉴의 수동
**Reload Config**/**Reset to Defaults**·설정 화면(GUI — [세팅 페이지](settings-page.md))이 있다. 의존성 순서상
config가 먼저 와야 뒤따르는 설정형 기능이 하드코딩 후 재작업되지 않는다([구현 계획](implementation-plan.md) 참조).
후속:

- **파일 변경 자동 감지 reload**: `behavior.auto-reload`(기본 on). macOS 는 FSEvents 가 config 파일이 든 폴더를 보고, 다시 읽을지는 내용 digest 로 Zig 가 판정한다(자기 write-back 은 다시 읽지 않는다). **Windows·Linux·모바일 host 엔 감시가 아직 없다**(그쪽은 Reload Config 만). 메뉴의 수동 **Reload Config**(파일 재로드해 재시작 없이 적용 — **모든 창과 퀵 터미널**에. 활성 창은 강제로 다시 읽고, 나머지는 `behavior.auto-reload` 와 무관하게 내용이 바뀌었으면 따라온다. 아직 파일에 안 쓴 세팅 편집이 있는 창은 그 편집을 잃지 않도록 미룬다)·**Reset to Defaults**(확인 모달 후 `session.keep-alive-after-quit`은 보존하고 나머지 config를 내장 기본값으로 되돌려 파일을 덮어씀. 덮어쓰기에 성공하면 다른 창과 퀵 터미널도 Reload Config 와 같은 규칙으로 따라온다 — 커맨드 팝업 "Reset All Settings to Defaults"와 같은 통합 리셋)는 구현됨.
