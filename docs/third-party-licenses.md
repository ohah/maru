# Third-party 라이선스와 Attribution

Maru 자체는 MIT 라이선스다([LICENSE](../LICENSE)). 이 문서는 Maru가 **번들·재배포하는 제3자 자산**과 그 라이선스, 그리고 우리가 지켜야 하는 의무를 단일 출처로 정리한다. 새 제3자 자산(폰트·아이콘·코드 등)을 동봉하면 반드시 이 문서를 갱신한다.

> 빌드/실행에만 쓰고 산출물에 **포함하지 않는** dev/test 의존성(libvterm·libghostty-vt 등)은 여기 대상이 아니다 — [project-rules.md](project-rules.md) §의존성, [references.md](references.md) 참고. 이 문서는 **배포물(`.app`/`.dmg`)에 실제로 들어가는** 자산만 다룬다.

## 번들 코드 라이브러리

바이너리에 링크되어 배포물에 포함되는 제3자 코드다. **폰트와 달리 원본 무수정 재배포가 아니라 컴파일 산출물이 들어가므로**, 라이선스 전문을 앱 리소스에 동봉하고 attribution을 유지한다.

| 라이브러리 | 용도 | 라이선스 | 출처 |
| --- | --- | --- | --- |
| tree-sitter (core) v0.26.13 | 편집기 syntax 1층 — 증분 파싱 런타임([native-editor-visual-mapping.md](native-editor-visual-mapping.md) §5.3) | MIT (© 2018 Max Brunsfeld) | <https://github.com/tree-sitter/tree-sitter> — 받는 것은 **crates.io 소스 배포본**이다(아래) |
| wuffs v0.4.0-alpha.10 | kitty graphics `f=100` PNG 디코드와 `window.background-image`([terminal-input-and-protocols.md](plans/terminal-input-and-protocols.md) §kitty graphics PNG) | MIT **또는** Apache-2.0 (© 2023 The Wuffs Authors) | <https://github.com/google/wuffs> — `release/c/wuffs-v0.4.c` 한 파일만 컴파일한다 |
| PCRE2 v10.48 (8-bit) | 편집기 정규식 찾기·바꾸기 | BSD 3-Clause (© University of Cambridge 및 기여자) | <https://github.com/PCRE2Project/pcre2> — 정적 링크, JIT 비활성. 앱 번들 `Resources/Licenses/pcre2-LICENCE.md`에 원문을 동봉한다 |
| tree-sitter grammar (언어별) | 각 언어의 생성 파서(`parser.c`) | **개별 확인** — permissive(MIT·Apache-2.0·BSD·ISC)만 채택하고 copyleft는 받지 않는다 | 언어별 저장소 |
| └ tree-sitter-zig v1.1.2 | `.zig` 파일의 생성 파서와 `queries/highlights.scm` | MIT (© 2024 Amaan Qureshi) | <https://github.com/tree-sitter-grammars/tree-sitter-zig> |
| └ tree-sitter-json v0.24.8 | `.json` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-json> |
| └ tree-sitter-markdown v0.5.1 | `.md` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter-grammars/tree-sitter-markdown> |
| └ tree-sitter-javascript v0.25.0 | `.js`·`.jsx`·`.mjs`·`.cjs` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-javascript> |
| └ tree-sitter-typescript v0.23.2 | `.ts`·`.tsx`·`.mts`·`.cts` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-typescript> |
| └ tree-sitter-c v0.24.1 | `.c`·`.h` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-c> |
| └ tree-sitter-cpp v0.23.4 | `.cc`·`.cpp`·`.hpp` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-cpp> |
| └ tree-sitter-python v0.25.0 | `.py`·`.pyi` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-python> |
| └ tree-sitter-go v0.25.0 | `.go` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-go> |
| └ tree-sitter-rust v0.24.0 | `.rs` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-rust> |
| └ tree-sitter-java v0.23.5 | `.java` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-java> |
| └ tree-sitter-ruby v0.23.1 | `.rb`·`.rake` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-ruby> |
| └ tree-sitter-php v0.24.2 | `.php`·`.phtml` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-php> |
| └ tree-sitter-kotlin 0.3.8 | `.kt`·`.kts` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/fwcd/tree-sitter-kotlin> |
| └ tree-sitter-bash v0.25.0 | `.sh`·`.bash`·`.zsh` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-bash> |
| └ tree-sitter-css v0.23.2 | `.css`·`.scss`·`.less` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-css> |
| └ tree-sitter-html v0.23.2 | `.html`·`.htm` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-html> |
| └ tree-sitter-yaml v0.7.2 | `.yml`·`.yaml` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter-grammars/tree-sitter-yaml> |
| └ tree-sitter-toml v0.7.0 | `.toml` 파일의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter-grammars/tree-sitter-toml> |
| └ tree-sitter-xml v0.7.0 | `.xml`·`.plist`·`.svg`·`.xsd`·`.xsl`·`.xslt`(XML)·`.dtd`(DTD) 파일의 생성 파서 둘과 `queries/{xml,dtd}/highlights.scm` | MIT | <https://github.com/tree-sitter-grammars/tree-sitter-xml> |
| └ tree-sitter-lua v0.5.0 | `.lua` 파일의 생성 파서와 `queries/highlights.scm` — 라이선스 파일이 `LICENSE.md` 다 | MIT | <https://github.com/tree-sitter-grammars/tree-sitter-lua> |
| └ tree-sitter-dockerfile v0.2.0 | `Dockerfile`·`Containerfile`·`*.dockerfile` 의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/camdencheek/tree-sitter-dockerfile> |
| └ tree-sitter-make v1.1.1 | `Makefile`·`GNUmakefile`·`makefile`·`*.mk` 의 생성 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter-grammars/tree-sitter-make> |
| └ tree-sitter-swift 0.7.4-with-generated-files | `.swift` 파일의 생성 파서와 `queries/highlights.scm` — 기본 태그에는 생성 파서가 없어 생성 파일이 든 태그다 | MIT | <https://github.com/alex-pinkus/tree-sitter-swift> |
| └ tree-sitter-sql v0.3.11 | `.sql` 파일의 생성 파서와 `queries/highlights.scm` — 태그 tarball 에는 생성 파서가 없어 release asset 이다 | MIT | <https://github.com/DerekStride/tree-sitter-sql> |
| └ tree-sitter-dart 커밋 `3f0c7a8309d8` | `.dart` 파일의 생성 파서와 `queries/highlights.scm` — 태그·릴리스가 없어 커밋 archive 다 | MIT | <https://github.com/UserNobody14/tree-sitter-dart> |
| └ tree-sitter-c-sharp v0.23.5 | `.cs`·`.csx` 파일의 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-c-sharp> |
| └ tree-sitter-objc v3.0.2 | `.m` 파일의 파서와 `queries/highlights.scm`(C 쿼리를 앞에 잇는다) | MIT | <https://github.com/tree-sitter-grammars/tree-sitter-objc> |
| └ tree-sitter-scala v0.26.2 | `.scala`·`.sc`·`.sbt` 파일의 파서와 `queries/highlights.scm` | MIT | <https://github.com/tree-sitter/tree-sitter-scala> |

- **코어는 GitHub 태그 tarball이 아니라 crates.io 소스 배포본을 받는다**(`build.zig.zon`이 근거를 갖는다). 상류 저장소의 `build.zig`가 Zig 0.16에서 제거된 API를 부르는데 `lazyDependency`는 그 파일을 **실행**하므로, 우리가 거기서 아무것도 안 가져와도 빌드가 죽는다. crates.io 배포본에는 `build.zig`가 없고 `src/`는 두 배포본이 동일하다 — **같은 코드, 같은 MIT 라이선스**이며 경로 접두사(`lib/`)만 다르다.
- **번들 언어는 명시 목록으로 관리한다** — grammar마다 `parser.c`가 붙어 배포물이 커지므로 열린 집합으로 두지 않는다. 목록과 추가 절차는 [네이티브 편집기 구현 계획](plans/native-editor.md)이 소유한다.
- **grammar를 추가하는 PR은 이 표에 행을 더한다.** 라이선스 확인 없이 grammar를 넣지 않는다.
- **라이선스 전문을 동봉한다 — 배포물에 들어간다.** `app_session/editor/syntax.zig`가 `syntax` 모듈을 `@import`하면서 코어와 grammar가 exe에 링크됐다(`nm` 실측: tree-sitter 심볼이 0개 → 8개). 폰트가 `Resources/Fonts/<Family>-OFL.txt`로 동봉되는 것과 같은 자리에 넣는다 — `Resources/Licenses/tree-sitter-LICENSE`와 `tree-sitter-<저장소>-LICENSE` 다 — 코어 하나와 grammar 저장소마다 하나(한 저장소가 두 grammar 를 내면 하나 — typescript/tsx·xml/dtd). 2026-08-29 실측 18개, 번들 언어 확대 BL1(2026-10-14)로 24개, BL2(Swift)로 25개, BL3(SQL·Dart)로 27개, BL4(C#·Objective-C·Scala)로 30개.
- **목록을 손으로 적지 않는다.** `build.zig`의 grammar 표가 복사 명령과 **확인 목록을 함께** 만든다 — 손으로 적으면 언어를 늘릴 때 한쪽만 빠지고, 그 누락은 아무 테스트도 안 깨뜨린다(재배포 의무의 성질이다). 빠지면 번들이 `error: bundled code library license missing or empty: … — 재배포 의무`로 **소리 내어 죽는다**.
- **한 저장소가 두 grammar 를 내면 라이선스는 하나다**(TypeScript/TSX). 표가 dep 단위로 중복을 걷는다.
- **wuffs 는 `.app` 뿐 아니라 wasm 배포물에도 들어간다.** `packages/core/wasm/maru-vt.wasm` 이 PNG 디코더를 품는다(실측 brotli 53 KB → 88 KB) — 그 배포 경로의 attribution 은 웹 패키지 쪽 라이선스 표기가 함께 진다. 동봉 파일은 `Resources/Licenses/wuffs-LICENSE` 하나이고, 그 한 파일에 MIT·Apache-2.0 **전문이 둘 다** 들어 있어 어느 쪽을 택하든 의무가 끝난다.
- 이것들이 [project-rules.md](project-rules.md) §의존성의 "런타임 의존성 기본 0"에 대한 **예외 네 건**이며, 각각 그 문서가 요구한 사용자 논의를 거쳤다(tree-sitter 2026-08-09, wuffs 2026-09-14, PCRE2 2026-09-28, ripgrep 2026-10-07).

## 프로젝트 검색 helper — ripgrep

2026-10-07 사용자가 VS Code 방식과 ripgrep 사용을 승인했다. 공식 [15.2.0 배포물](https://github.com/BurntSushi/ripgrep/releases/tag/15.2.0)의
arm64·x86_64 macOS 아카이브와 바이너리를 `vendor/ripgrep/15.2.0/manifest.json`의 SHA-256으로 고정한다.
`tools/build-ripgrep.py`는 다운로드 없이 검증·추출·universal 결합·ad-hoc 서명을 하고, `.app`은
`Contents/Helpers/rg` 하나와 `Resources/Licenses/ripgrep-*` notices를 동봉한다.
release universal 스크립트도 helper의 두 아키텍처와 안쪽부터의 hardened runtime 서명을 확인한다.

rg는 MIT/Unlicense 이중 라이선스이며 공식 배포본의 COPYING·LICENSE-MIT·UNLICENSE를 보존한다.
정적 PCRE2 10.45의 BSD 전문, 바이너리에서 확인한 Rust commit의 MIT 전문도 추가했다.
상류 Cargo.lock의 registry 패키지 48개의 notices 108개와 source crate checksum 인벤토리를 보존한다.
이 목록은 build/dev/타 플랫폼 패키지까지 포함한 상위 집합이며 모두 macOS에 링크됐다는 뜻은 아니다.
UEFI 전용 getrandom 분기의 r-efi는 macOS 바이너리에 링크되지 않아 제외했다.
각 license의 hash 검증·복사 목록은 manifest 한 곳에서 나오며 실제 앱의 114파일과 대조했다.

실측한 universal helper는 8,465,840byte(서명된 개발 산출물)이며 원본 두 아카이브 합계는 3,642,568byte다.
동적 라이브러리는 macOS 시스템 libiconv/libSystem이고 Homebrew PCRE2를 요구하지 않는다.
arm64 minimum OS는 11.0, x86_64는 10.12로 앱의 macOS 11 하한을 충족한다.
Hardened runtime ad-hoc 서명한 실제 helper에서도 PCRE2 lookbehind 실행을 확인했다.
Developer ID 공증은 기존 release 작업에서 실행하며 이번 로컬 검사로 공증 완료를 주장하지 않는다.

버전 변경 시 공식 아카이브/실행 파일·Cargo.lock·Rust/PCRE2 notices를 다시 확인하고 manifest와
license-inventory를 함께 갱신한다. 버전·라이선스·한쪽 아키텍처가 빠지면 준비가 실패한다.

## 번들 폰트

`assets/fonts/<Family>/`의 폰트를 `build.zig`가 `Maru.app/Contents/Resources/Fonts/`로 복사하고, `MaruAppHost-Info.plist.in`에서 생성한 plist의 `ATSApplicationFontsPath`가 실행 시 등록한다(메커니즘 단일 출처: [font-strategy.md](font-strategy.md) §번들 폰트). 동봉 폰트는 모두 **원본 무수정**으로 재배포한다.

| 패밀리 | 버전 | 라이선스 | 저작권 | 출처 |
| --- | --- | --- | --- | --- |
| JetBrains Mono | 2.304 | OFL 1.1 | Copyright 2020 The JetBrains Mono Project Authors | <https://github.com/JetBrains/JetBrainsMono> |
| Fira Code | 6.2 | OFL 1.1 | Copyright 2014–2021 The Fira Code Project Authors | <https://github.com/tonsky/FiraCode> |
| Cascadia Code | v2407.24 | OFL 1.1 (RFN "Cascadia Code") | © 2021 Microsoft Corporation | <https://github.com/microsoft/cascadia-code> |
| Hack | v3.003 | MIT + Bitstream Vera | © 2018 Source Foundry Authors / © 2003 Bitstream, Inc. | <https://github.com/source-foundry/Hack> |
| Jetendard | v0.1.0 | OFL 1.1 (RFN "Jetendard") | Copyright © 2026 Jung Woong Park | <https://github.com/kuskhan/jetendard> |

각 라이선스 전문은 폰트 옆(`assets/fonts/<Family>/OFL.txt` 또는 `LICENSE.md`)에 두고, 번들에도 패밀리명 프리픽스로 함께 들어간다(`Resources/Fonts/<Family>-OFL.txt` 등).

## 번들 아이콘 (GitHub Octicons)

`assets/icons/`의 SVG 중 아래 15종은 **GitHub Octicons**(primer/octicons, MIT) 유래다. 빌드 준비 단계에서 `tools/svg_to_coverage.py`가 coverage 마스터로 변환해 커밋된 `src/renderer/icon_coverage_data.zig`(+ `src/platform/macos/icon_codepoints.h`)에 들어가고, 앱이 이 데이터를 렌더하므로 **파생 형태(coverage 데이터)로 배포물에 포함**된다. SVG 파일 자체는 번들에 복사되지 않는다.

아래 모든 아이콘(Octicons 유래와 Maru 자작 모두)에 공통: `tools/svg_to_coverage.py`의 manifest는 각 exact path/codepoint/SHA-256을 커밋된 Zig 데이터에 기록한다. 기본 Zig test는 외부 도구 없이 실제 SVG SHA-256과 C/Zig registry를 검증하고, `mise run icons:check`는 `rsvg-convert`/Pillow가 있는 개발 환경에서 SVG→coverage 재생성 drift까지 확인하는 opt-in gate다.

| 아이콘 | 파일 | 라이선스 | 저작권 | 출처 |
| --- | --- | --- | --- | --- |
| bell · folder · gear · git-branch · mark-github · plus · search · sidebar-collapse | `assets/icons/<이름>.svg` | MIT | © GitHub, Inc. | <https://github.com/primer/octicons> |
| chevron-down · chevron-right | `assets/icons/<이름>.svg` | MIT | © GitHub, Inc. | 〃 |
| reset(Octicons `sync` 파생) | `assets/icons/reset.svg` | MIT | © GitHub, Inc. | 〃 |
| tight 변형: chevron-down-tight · chevron-right-tight · reset-tight · search-tight | `assets/icons/<이름>.svg` | MIT | © GitHub, Inc. | 〃 |

- **tight 변형도 같은 유래다.** 이들은 새 그림이 아니라 위 Octicon을 슬롯에 더 채우도록 조정한 변형이고(`search-tight.svg`는 path가 `search.svg`와 완전히 동일, `reset-tight.svg`는 `reset.svg`와 동일), 코드에서는 별도 이름이 아니라 `icons.Fit.tight`로 고른다([chrome-strategy.md](chrome-strategy.md) §9.7). 파생물도 MIT 고지 대상이므로 여기 함께 적는다.
- 라이선스 전문은 `assets/icons/LICENSE-octicons.txt`에 둔다(MIT — 저작권·허가 고지 유지 의무). **그 파일이 실제 번들 고지의 단일 출처이고, 이 표는 그것을 문서에 비추는 사본이다** — 자산을 추가·변형하면 둘 다 갱신한다.
- `sparkle.svg`·`diamond.svg`·`host.svg`는 Maru 자작이라 이 표 대상이 아니다(Maru 본체 MIT). `host.svg`는 파일 헤더 주석에, `sparkle.svg`·`diamond.svg`는 `assets/icons/LICENSE-octicons.txt`의 예외 문단에 provenance가 있다.
- **상표 주의**: `mark-github.svg`는 GitHub 로고 마크다. 라이선스(MIT)와 별개로 GitHub 상표이므로, GitHub(리포·프로필)로 연결하는 표시 용도로만 쓴다(<https://github.com/logos> 가이드라인). 현재 용도(사이드바 카드의 GitHub 리포 표시, [서비스 화면](service-views.md)을 여는 아이콘)는 이 범위 안이다.
- 배포물 내 고지 노출은 아래 "About 화면 attribution"과 같은 후속으로 묶는다(현재는 리포 내 라이선스 파일 + 이 문서로 기록).

### Maru 자작 Explorer 아이콘

아래 18종은 이 Explorer scrollbar/icon 작업에서 처음 만든 **Maru 원본 자산**이며 외부 SVG를 복사·변형하지 않았다. 자산 세트 이름/버전은 `Maru Explorer Icons v1`, source는 이 저장소의 해당 파일, 라이선스는 Maru 본체와 같은 MIT([LICENSE](../LICENSE)), 저작권자는 Maru contributors다. 따라서 third-party 고지 대상은 아니지만 provenance가 모호해지지 않도록 여기에 고정한다.

| 분류 | 파일 |
| --- | --- |
| 공통/파일 형식 | `recent.svg`, `folder-open.svg`, `file.svg`, `file-code.svg`, `document.svg`, `image.svg`, `file-config.svg`, `archive.svg`, `package.svg`, `web.svg`, `data.svg` |
| 의미 폴더 | `folder-source.svg`, `folder-test.svg`, `folder-docs.svg`, `folder-assets.svg`, `folder-config.svg`, `folder-dependency.svg`, `folder-output.svg` |

### 서비스 로고

[서비스 화면](service-views.md)을 여는 아이콘이다. 색마다 파일을 나눴을 뿐 모양은 원본 그대로다. 나눈 파일을 겹치면 로고 하나가 된다.

| 로고 | 파일 | 라이선스 | 상표 | 출처 |
| --- | --- | --- | --- | --- |
| Slack | `service-slack-blue.svg` · `-green` · `-yellow` · `-red` | 상표(아래) | Slack Technologies, LLC | <https://slack.com/media-kit> 의 마크(경로는 <https://github.com/pheralb/svgl> 의 사본) |
| Notion | `service-notion.svg`(바탕) · `service-notion-ink.svg`(선) | 상표(아래) | Notion Labs, Inc. | 〃 |
| Jira | `service-jira.svg`(바탕) · `service-jira-mark.svg`(표식) | Apache-2.0 | Atlassian | `@atlaskit/logo` 23.4.1 의 `JiraIcon` |
| GitHub | `mark-github.svg`(위 Octicons 와 같은 파일) | MIT | GitHub, Inc. | Octicons 의 `mark-github` |

- **상표 주의**: 저작권 라이선스와 별개로 네 로고는 각 회사의 상표다. 그 서비스의 화면을 여는 아이콘으로만 쓰고, 모양이나 색을 바꾸지 않으며, Maru 가 그 회사의 제품이거나 제휴한 것처럼 보이는 자리에 쓰지 않는다.
- Jira 는 Atlassian 이 npm 에 올린 패키지에서 가져왔다(Apache-2.0, © Atlassian). 두 경로를 파일로 나눈 것 말고는 바꾸지 않았다. 라이선스 전문은
  `assets/icons/LICENSE-atlaskit-logo.txt` 에 둔다.

### Maru 자작 방향키 아이콘

`arrow-up.svg`·`arrow-down.svg`·`arrow-left.svg`·`arrow-right.svg` 넷은 **모바일 보조 키바**용으로
이 작업에서 처음 만든 **Maru 원본 자산**이며 외부 SVG를 복사·변형하지 않았다. 기존
`chevron-*.svg`의 획 굵기(.75)와 `0 0 16 16` viewBox를 맞춰 같은 세트로 보이게 그렸다.
라이선스는 Maru 본체와 같은 MIT([LICENSE](../LICENSE)), 저작권자는 Maru contributors다.

**왜 폰트 글자가 아니라 아이콘인가**: `↑↓←→`(U+2190~2193)는 폰트마다 작게 디자인돼 44px 키캡
안에서 `esc`·`tab` 라벨보다 훨씬 작아 보였다(화면으로 확인). 합성 아이콘은 슬롯을 가장자리까지
채우므로 크기를 우리가 정한다. 같은 이유가 §9.6(헤더 아이콘)에도 적혀 있다.

### Maru 자작 자동완성 kind 아이콘

`kind-function.svg`·`kind-variable.svg`·`kind-type.svg`·`kind-keyword.svg`·`kind-module.svg`·`kind-snippet.svg`·`kind-property.svg`·`kind-word.svg`
여덟은 **자동완성 목록의 kind 열**용으로 이 작업에서 처음 만든 **Maru 원본 자산**이며 외부 에디터의 아이콘을 복사·변형하지 않았다. 은유(함수=정육면체, 속성=열쇠, 모듈=중괄호, 스니펫=점선 상자)는 편집기 관례를 참고했고, 기하(path)는 전부 독립 제작이다.
`0 0 16 16` viewBox, 획 굵기 1.25 로 한 세트를 맞췄고, 색은 자산이 아니라 그리는 쪽(kind 별 syntax 역할)이 입힌다.
라이선스는 Maru 본체와 같은 MIT([LICENSE](../LICENSE)), 저작권자는 Maru contributors다.

## 파일 패널 웹 런타임

FP4부터 `web/dist/bundle.js`가 앱 `Resources/web/`에 포함된다. 직접 런타임 의존성은 DOMPurify, Mermaid, remark/unified·rehype 계열, KaTeX, Prism 계열과 CodeMirror 6이며 exact 버전은 `web/package.json`·`bun.lock`이 단일 출처다. 실제 번들에 들어갈 수 있는 transitive production graph의 이름·버전·SPDX와 license/notice 전문은 build가 `Resources/web/THIRD_PARTY_NOTICES.txt`로 생성한다.

FP12(text kind 소스 편집기, docs/file-panel-kinds.md §2.2)는 CodeMirror 6 언어 패키지를 추가한다: `@codemirror/lang-json@6.0.2`, `@codemirror/lang-python@6.2.1`, `@codemirror/lang-xml@6.1.0`, `@codemirror/lang-yaml@6.1.3`(신규)와 이미 transitive로 있던 `@codemirror/lang-javascript@6.2.5`·`@codemirror/lang-css@6.3.1`(직접 선언). 후속(VSCode식 확장·들여쓰기)으로 `@codemirror/legacy-modes@6.5.3`(toml·shell·rust·go·c/c++ 등 StreamLanguage)와 `@codemirror/autocomplete@6.20.3`(closeBrackets)을 더한다. 모두 MIT이며 각 Lezer 문법(`@lezer/json`·`@lezer/python`·`@lezer/xml`·`@lezer/yaml` 등)도 MIT다. `web:licenses` 감사가 전체 lock 그래프 SPDX를 allowlist로 검증하고 exact 버전은 위 SSOT를 따른다.

FP14b(2026-07-28)에서 image가 격리 `loadFileURL`(WebKit image document + 주입 뷰어 스크립트)로 옮겨가며 **`panzoom@9.4.4` 직접 의존을 제거했다** — 팬/줌은 이제 네이티브 문서에 주입하는 스크립트가 담당한다(`amator`·`ngraph.events`·`wheel`·`bezier-easing` transitive도 함께 빠진다). FP14 당시 이 의존을 둔 이유는 신뢰 shell 안 `<img>`의 CSSOM transform 조작이었고, 그 shell 경로 자체가 사라졌다.

- walker는 root `dependencies`에서 시작해 production dependency/optionalDependency만 Node resolution 규칙으로 추적하고 devDependencies(`@zntc/core`, Oxc, Bun types, jsdom)는 제외한다.
- 새 runtime package의 manifest·license 판정·전문이 없으면 build가 실패한다. npm workspace 배포본에 전문이 없는 `rehype-katex@7.0.1`·`remark-math@6.0.0`은 해당 remark-math 릴리스의 MIT 전문을 `web/licenses/remark-math-MIT.txt`에 고정한 exact-version fallback만 사용한다.
- `web:licenses`는 설치된 전체 lock graph의 SPDX allowlist를 별도로 감사하고 GPL/LGPL/AGPL 계열을 허용하지 않는다. runtime notice test는 production 포함/dev 제외와 전문 누락 fail-closed를 고정한다.

## Chromium 엔진 (`maru-chromium` — 선택 설치)

`.browser` 탭의 Chromium 엔진(CEF 오프스크린 sidecar, [web-osr-backend.md](plans/web-osr-backend.md))은 Maru.app·dmg 에 **들어가지 않는다**. 사용자가 따로 설치하는 `maru-chromium` formula 가 설치 디렉터리(`libexec`)에 둔다 — 그래서 위 「번들 코드 라이브러리」와 별도로 여기 적는다(Maru.app·dmg 에 동봉하는 자산의 규칙은 아래 「동봉 자산 추가 규칙」).

| 자산 | 라이선스 | 설치물 안의 전문 |
| --- | --- | --- |
| CEF(Chromium Embedded Framework) 156.0.35 — `Chromium Embedded Framework.framework` | BSD 3-Clause (© Marshall A. Greenblatt, Google Inc.) | `licenses/CEF-LICENSE.txt`(SDK 의 `LICENSE.txt`) |
| Chromium 156.0.8078.149 와 그 제3자 구성요소 | 구성요소별 — `CREDITS.html` 에 492 개(154 는 766 개였다), BSD·MIT·Apache-2.0 가 대부분이고 라이선스 글에 LGPL 이 나오는 것이 32 개(FFmpeg·WebKit 등 — 이중 라이선스 포함). **Chromium 전체 목록이라 mac 빌드에 들어가지 않는 것(Android NDK·gtk·libsecret 등)도 섞여 있다** | `licenses/CHROMIUM-CREDITS.html`(SDK 의 `CREDITS.html` — 구성요소마다 전문) |

- 둘 다 `zig build web-sidecar-dist` 가 SDK 에서 그대로 복사한다 — CEF 를 올리면 전문도 함께 바뀐다.
- `maru-chromium` 의 formula 는 CEF 공식 배포본(`cef-builds.spotifycdn.com`, sha256 고정 — `tools/cef-sdk-fetch.sh`)을 사용자 맥에서 받아 쓴다. 프레임워크 바이너리를 Maru 가 다시 올려 배포하지 않는다.
- **LGPL 구성요소**: 프레임워크 바이너리를 Maru 가 직접 배포하게 되면(bottle·dmg 동봉·앱 내려받기 — 지금은 하지 않는다, D8) 그 소스 제공 의무를 따로 검토한다.
- About 화면 attribution(아래 권장)에 Chromium 을 넣는 것은 Chromium 엔진을 쓸 때만 해당한다(후속).

## 라이선스별 의무와 충족 방법

### SIL Open Font License 1.1 (OFL) — JetBrains Mono · Fira Code · Cascadia Code · Jetendard

OFL은 폰트 전용 자유 라이선스로, **앱에 임베드·번들·재배포(무료/상용 무관)가 명시적으로 허용된 사용 방식**이다. 로열티·사용료 없음. 의무는 셋:

1. **라이선스·저작권 고지 동봉** — 폰트 사본마다 OFL 전문과 copyright를 함께 배포한다.
   - 충족: `assets/fonts/<Family>/OFL.txt`를 두고 빌드가 번들 `Resources/Fonts/`에 복사한다.
2. **폰트 단독 판매 금지** — 폰트는 더 큰 소프트웨어 패키지의 일부로만 배포·판매할 수 있다(폰트 파일만 따로 팔 수 없다).
   - 충족: Maru 앱 번들의 일부로만 배포한다.
3. **Reserved Font Name(RFN)** — RFN이 지정된 폰트는 **수정본**에 그 이름을 쓸 수 없다(수정본은 다른 이름으로, 역시 OFL로 배포).
   - 충족: RFN이 걸린 Cascadia Code("Cascadia Code")와 Jetendard("Jetendard")는 각각 해당 이름으로 배포되는 릴리스 자산을 사용한다. 향후 이 자산을 다시 서브셋·패치하는 경우에는 반드시 RFN과 다른 패밀리명으로 바꾸고 OFL로 배포한다.

### MIT + Bitstream Vera — Hack

Hack는 두 부분으로 나뉜다:
- **Hack 본체(MIT, Source Foundry)**: 저작권·라이선스 고지만 유지하면 단독 판매·이름·임베드 제약이 없다.
- **DejaVu 유래 부분(Bitstream Vera License)**: 저작권 고지 유지에 더해 **Reserved Font Name "Bitstream"·"Vera"**가 걸려 있다 — 수정본(파생)에 이 이름을 쓸 수 없다(Cascadia의 RFN과 동형). 우리는 **무수정 원본**을 재배포하므로 현재는 무관하지만, Hack을 서브셋·패치하려면 "Bitstream"/"Vera"를 패밀리명에 쓰면 안 된다.

의무 요약: 저작권·라이선스 고지 유지 + (수정 시) Bitstream Vera RFN 회피. 임베드·번들 자체는 제약 없음.
- 충족: `assets/fonts/Hack/LICENSE.md`(MIT + Bitstream Vera 전문, RFN 조항 포함)를 두고 번들에 동봉한다.

### Jetendard의 파생 폰트 고지

Jetendard는 JetBrains Mono Nerd Font Mono와 Pretendard를 결합해 만든 OFL 1.1 파생 폰트다. Maru는 upstream 릴리스 v0.1.0의 `Regular`·`Bold`·`Italic`·`BoldItalic` TTF와 upstream `LICENSE` 전문을 원본 그대로 번들한다. Jetendard 자체의 Reserved Font Name은 `Jetendard`이며, 자산을 다시 수정하지 않으므로 이 이름을 사용한다. 상위 프로젝트의 고지와 라이선스는 upstream 라이선스 문서가 참조하는 각 프로젝트의 원문을 따른다.

## About 화면 attribution(권장)

법적 최소 의무는 번들 내 라이선스 파일로 충족되지만, 관례상 앱 About/정보 화면이나 배포 페이지에 동봉 폰트의 라이선스 고지를 노출하는 것을 권장한다. 노출 시 위 표(패밀리·버전·라이선스·저작권)를 그대로 쓴다. (미구현 — 후속.)

## 동봉 자산 추가 규칙

새 폰트(또는 그 밖의 제3자 자산)를 번들에 추가할 때:

1. **라이선스 호환 확인** — 재배포·임베드 허용 라이선스인지 본다(OFL·MIT·Apache-2.0 등). 불확실하면 사용자와 논의한다([project-rules.md](project-rules.md) §의존성).
2. **원본 무수정 원칙** — 가능하면 원본을 그대로 넣는다. 수정(서브셋·패치)이 필요하면 RFN·상표·라이선스 표기 의무를 먼저 확인한다.
3. **라이선스 파일 동봉** — 자산 옆에 라이선스 전문을 둔다. 폰트는 `assets/fonts/<Family>/`(`OFL.txt`/`LICENSE.md` — `build.zig` 번들 단계가 패밀리명 프리픽스로 자동 복사), 아이콘처럼 파생 형태로만 배포물에 들어가는 자산은 원본 옆(`assets/icons/LICENSE-*.txt` 등)에 둔다.
4. **이 문서 갱신**(폰트는 [font-strategy.md](font-strategy.md) 표도) — 이름·버전·라이선스·저작권·출처를 기록한다.


## Unicode 검색 데이터

검색용 simple case folding 표는 [Unicode 17.0.0 CaseFolding.txt](https://www.unicode.org/Public/17.0.0/ucd/CaseFolding.txt)의 C/S 데이터를 사용한다.
라이선스는 Unicode License V3이며 전문은 [assets/unicode/LICENSE.txt](../assets/unicode/LICENSE.txt)에 보존한다.
macOS 앱에는 `Contents/Resources/Licenses/unicode-LICENSE.txt`로 동봉한다. WASM 검색도 이 표를 사용하므로
`@maru/core`에는 `licenses/Unicode-LICENSE.txt`를 포함하고 패키지 SPDX에 `Unicode-3.0`을 명시한다.
별도 런타임 라이브러리는 추가하지 않는다.
`tools/generate-search-case-fold.py`는 고정 SHA-256의 공식 데이터만 받아 표를 재생성하며 네트워크를 사용하지 않는다.
