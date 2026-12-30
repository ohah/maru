# macOS 브라우저 동영상 재생 확인

`browser.engine`은 [브라우저 설정](configuration.md)에서 고른다. 같은 탭에서 재시도해도 현재 엔진에 없는 코덱은 추가되지 않는다.
기본 CEF 156.0.35에서는 WebM(VP9)은 재생됐고 H.264 영상과 AAC 음성은 거부됐다. macOS에서 이 형식이 필요하면
`browser.engine = webkit`을 지정하고 Maru를 다시 시작할 수 있다. 두 엔진은 로그인 정보를 공유하지 않는다.

## 로컬 Chromium 빌드

[CEF 빌드 도구](../tools/build-cef-media.py)는 Maru가 고정한 버전의 CEF를 소스에서 빌드하고 별도 디렉터리에
`maru-chromium`을 만든 뒤 실제 Maru의 Chromium 탭에서 시험한다. 개발자용 선택 실행이다.
기본 SDK 캐시, Homebrew 설치, 실행 중인 Maru, 사용자 설정을 바꾸지 않는다.
기본 CEF 배포본을 다시 패키징하는 것으로는 코덱 구성이 달라지지 않는다.

- [CEF의 macOS 빌드 안내](https://github.com/chromiumembedded/cef/blob/ee5e2fa6b9f1e76853dbb0e88f866bbbca58ee78/docs/automated_build_setup.md#macos-configuration)를 따른다. Xcode가 있는 Mac에서 RAM 16GB 이상과 여유 공간 200GB 이상을 준비한다. 소스와 도구를 내려받는다.
- Zig 버전은 저장소의 `.mise.toml`을 따른다. 시험에는 Python 3와 `libx264`, `aac`, `libvpx-vp9` 인코더가 있는 `ffmpeg`가 필요하다.
- 빌드 출력은 기존 디렉터리 아래의 **새 경로**를 쓴다. CEF 도구가 경로를 공백에서 나누므로 소스 빌드 경로에는 공백을 넣지 않는다.
- 실행할 개발용 Maru 번들이 없으면 `zig build macos-app-build -Doptimize=ReleaseSafe`로 만든다. Hardened Runtime으로 서명한 앱은 개발용 엔진 경로를 무시한다.

~~~sh
python3 tools/build-cef-media.py --app zig-out/Maru.app --output /Volumes/Build/maru-media
~~~

빌드 도구는 내려받은 CEF 자동화 스크립트의 SHA-256을 확인한다. `proprietary_codecs=true`와
`ffmpeg_branding=Chrome`을 지정해 Release용 SDK를 만들고 생성된 GN 인자와 SDK 버전을 확인한다.
이미 별도로 만든 신뢰할 수 있는 SDK 디렉터리가 있으면 같은 명령에 `--sdk 경로`를 더해 CEF 소스 빌드를 생략할 수 있다.
이 경우 SDK의 버전과 커밋 검사는 출처 검증을 대신하지 않는다. SDK는 네이티브 실행 코드를 포함한다.

성공하면 출력 디렉터리 안의 `stage/maru-chromium`이 시험을 통과한 엔진이다.
개발용 앱에서 이 디렉터리를 `MARU_WEB_OSR_DIR`로 지정하면 된다. 결과는 `playback/result.json`에 남는다.
빌드나 재생 시험이 실패한 디렉터리는 배포 대상으로 쓰지 않는다.

[CEF의 코덱 라이선스 논의](https://github.com/chromiumembedded/cef/issues/3559)와
[Maru의 배포 의존성 정책](third-party-licenses.md)을 참고한다. 이 개발 빌드는 공식 배포물에 포함하지 않는다.
외부에 배포하려면 코덱 특허 사용권과 배포 조건을 별도로 검토해야 한다.
DRM 서비스의 인증, 콘텐츠 복호화 모듈 제공과 서비스별 재생 호환성은 이 시험의 범위에 들지 않는다.

## 엔진별 재생 시험

[재생 시험](../tools/test-browser-media-app.py)만 실행할 수도 있다. 아래 명령은 WebKit을 검사한다.
Chromium은 `--sidecar`에 시험할 설치 디렉터리를 지정한다. 지정한 엔진이 실제로 선택되지 않으면 실패한다.

~~~sh
python3 tools/test-browser-media-app.py \
  --app zig-out/Maru.app/Contents/MacOS/maru-macos-app \
  --cli zig-out/Maru.app/Contents/MacOS/maru \
  --output /tmp/maru-webkit-media
~~~

시험은 격리한 HOME과 루프백 서버에서 합성 영상과 무음 트랙을 사용한다. 다음 다섯 가지를 모두 만족해야 성공한다.

- WebM(VP9) 영상이 재생된다.
- H.264와 AAC가 든 MP4가 재생된다.
- Media Source Extensions로 분할 MP4를 추가해 재생할 수 있다.
- HLS 플레이어가 갱신된 목록과 새 영상 조각을 받으며 재생을 이어 간다. 미리 생성한 조각을 매초 순서대로 공개한다.
- AAC만 든 파일의 재생 시간이 흐른다.

영상은 실제 프레임 콜백과 영상의 시간 진행을 함께 검사한다. 무음 AAC 시험은 스피커 출력이나 음질을 검증하지 않는다.
