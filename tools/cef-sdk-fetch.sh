#!/bin/sh
# 웹 OSR sidecar 의 CEF SDK 를 받아 해시를 확인하고 캐시에 푼다(W1b, docs/plans/web-osr-backend.md).
#
# 스크립트로 받는 까닭: CEF 는 `.tar.bz2` 로만 배포됐고 `zig fetch` 는 bz2 를 못 푼다(실측 — `unknown file type`). 156 부터
# `.tar.xz` 로 바뀌었지만 opt-in 받기·소유자 확인·캐시 표지가 여기 있어 그대로 쓴다.
# CEF 는 프로젝트 규칙 「의존성」 예외 ⑤ 이라 이 스크립트는 opt-in 경로(`mise run web-sidecar*`)에서만 돈다.
#
# 사용: tools/cef-sdk-fetch.sh           마지막 줄에 SDK 디렉터리 경로를 찍는다
# 환경: MARU_CEF_CACHE    캐시 뿌리(기본 ~/Library/Caches/maru/cef)
#       MARU_CEF_ARCHIVE  이미 받은 .tar.xz — 받지 않고 이것을 쓴다(해시 확인은 똑같이 한다)
#
# 버전을 올릴 때: 아래 version 과 두 sha256, formula(`packaging/homebrew/maru-chromium.rb`), API 버전 두 자리(`cef.zig`·
# `build/web_sidecar.zig`), 라이선스 표(`docs/third-party-licenses.md`)를 함께 바꾸고 회귀 시험(계획 §4)을 다시 돈다. 파일 이름의
# 확장자도 인덱스에서 확인한다. 고르는 판: CEF 문서의 「Current Release Branches (Supported)」 가운데 안정·장기 지원 판.
# sha256 은 CEF 인덱스(sha1 만 준다)의 sha1 과 일치한 배포본으로 쟀다(2026-12-24).
set -eu

version="156.0.35+gee5e2fa+chromium-156.0.8078.149"
case "$(uname -m)" in
  arm64) platform=macosarm64; sha256=0e5581353f2afa0dcc514a11e64a69e3b168da04d5e85d92b8c820b69847d6fd ;;
  x86_64) platform=macosx64; sha256=a07feffbbd3ad136cdb3e088868ee222d852898b7d1c6c8165f4bb432fd0cc35 ;;
  *) echo "cef-sdk-fetch: 지원하지 않는 아키텍처 $(uname -m)" >&2; exit 1 ;;
esac

name="cef_binary_${version}_${platform}_minimal"
cache="${MARU_CEF_CACHE:-$HOME/Library/Caches/maru/cef}"
dest="$cache/$name"

# 표지에는 확인한 sha256 을 적는다 — 고정값이 바뀌면 옛 캐시를 믿지 않는다. 남이 심어 둔 캐시도 믿지 않는다(소유자 확인).
verified() {
  [ -f "$dest/.maru-verified" ] && [ -O "$dest" ] && [ "$(cat "$dest/.maru-verified")" = "$sha256" ]
}
if verified; then
  echo "$dest"
  exit 0
fi

mkdir -p "$cache"
# 동시에 두 번 돌면 한쪽의 rm -rf 와 다른 쪽의 표지가 엇갈려 반쯤 지운 캐시에 표지가 남을 수 있다 — mkdir 잠금으로 줄 세운다.
lock="$cache/.lock"
waited=0
until mkdir "$lock" 2>/dev/null; do
  waited=$((waited + 1))
  if [ "$waited" -gt 900 ]; then
    echo "cef-sdk-fetch: 잠금($lock)을 15 분 기다렸다 — 다른 실행이 없으면 지운다" >&2
    exit 1
  fi
  sleep 1
done
work=$(mktemp -d "$cache/.fetch.XXXXXX")
trap 'rm -rf "$work"; rmdir "$lock" 2>/dev/null' EXIT
trap 'exit 130' INT TERM
# 잠금을 기다리는 사이 다른 실행이 끝냈을 수 있다.
if verified; then
  echo "$dest"
  exit 0
fi

archive="${MARU_CEF_ARCHIVE:-}"
if [ -z "$archive" ]; then
  archive="$work/sdk.tar.xz"
  url="https://cef-builds.spotifycdn.com/$(printf %s "$name" | sed 's/+/%2B/g').tar.xz"
  echo "cef-sdk-fetch: $url 받는 중(약 110MB)" >&2
  curl --fail --location --silent --show-error --output "$archive" "$url"
fi

actual=$(shasum -a 256 "$archive" | cut -d' ' -f1)
if [ "$actual" != "$sha256" ]; then
  echo "cef-sdk-fetch: sha256 불일치 — 기대 $sha256, 실제 $actual" >&2
  exit 1
fi

tar -xJf "$archive" -C "$work"
if [ ! -d "$work/$name/Release/Chromium Embedded Framework.framework" ]; then
  echo "cef-sdk-fetch: 풀린 배포본에 프레임워크가 없다" >&2
  exit 1
fi
rm -rf "$dest"
mv "$work/$name" "$dest"
printf %s "$sha256" > "$dest/.maru-verified"
echo "$dest"
