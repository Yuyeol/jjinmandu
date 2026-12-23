#!/bin/bash
# 찐만두를 이 맥에서 직접 빌드해 ~/Applications에 넣고 켠다.
# 관리자 권한을 쓰지 않고, 아무것도 내려받지 않는다.
set -euo pipefail
here="$(cd -- "$(dirname -- "$0")" && pwd)"
if ! xcrun --find swiftc > /dev/null 2>&1; then
  echo "빌드 도구가 없어요. 아래를 실행해 설치한 뒤 다시 해 주세요."
  echo "  xcode-select --install"
  exit 1
fi
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
echo "빌드하는 중이에요. 1분쯤 걸려요."
if ! bash "$here/native/build.sh" "$here/web" "$work/찐만두.app" > "$work/log" 2>&1; then cat "$work/log" >&2; exit 1; fi
app="${DEST:-$HOME/Applications}/찐만두.app"
pkill -f "$app/Contents/MacOS/ManduCat" || true
mkdir -p "$(dirname "$app")"
rm -rf -- "$app" # 앞서 설치한 찐만두만 새것으로 바꾼다. 친해진 정도와 설정은 따로 저장돼 남는다.
mv "$work/찐만두.app" "$app"
echo "설치했어요: $app"
[ "${OPEN:-1}" = 1 ] && open "$app" || true
