#!/bin/bash
set -euo pipefail
here="$(cd -- "$(dirname -- "$0")" && pwd)"
if [ "$#" -ne 2 ]; then
  printf 'Usage: bash %s <local-web-resources-directory> <new-output.app>\n' "$0" >&2
  exit 2
fi
resources="$1"
app="$2"
test -f "$resources/pet.html"
case "$app" in *.app) ;; *) echo "Output must end in .app" >&2; exit 2 ;; esac
if [ -e "$app" ]; then echo "Output already exists; choose a new .app path." >&2; exit 2; fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/ModuleCache"
cp "$here/Info.plist" "$app/Contents/Info.plist"
for f in "$resources/"*; do
  case "$f" in *.html|*.js|*.css|*.png|*.svg|*.wav|*.woff2|*.icns) cp "$f" "$app/Contents/Resources/";; esac
done
if [ ! -f "$app/Contents/Resources/Mandu.icns" ] && [ -f "$here/../package/Mandu.icns" ]; then
  cp "$here/../package/Mandu.icns" "$app/Contents/Resources/Mandu.icns"
fi
compile() { # 추가 인자... : 앱 실행 파일을 만든다
  MACOSX_DEPLOYMENT_TARGET=13.0 xcrun swiftc -parse-as-library -O -module-cache-path "$app/Contents/ModuleCache" \
    -framework AppKit -framework WebKit "$here/ManduMain.swift" "$here/DesktopWorld.swift" "$@"
}
binary="$app/Contents/MacOS/ManduCat"
if [ "${UNIVERSAL:-0}" = 1 ]; then # 나눠 줄 때: 인텔 맥에서도 열리게 두 벌을 합친다
  for arch in arm64 x86_64; do compile -target "$arch-apple-macos13.0" -o "$app/Contents/ModuleCache/$arch"; done
  lipo -create "$app/Contents/ModuleCache/arm64" "$app/Contents/ModuleCache/x86_64" -output "$binary"
else
  compile -o "$binary"
fi
rm -rf -- "$app/Contents/ModuleCache"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"

