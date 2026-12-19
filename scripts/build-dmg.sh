#!/bin/zsh
# 다른 맥에 옮겨 설치할 dist/Lipsync.dmg 를 만든다. 열면 앱과 응용 프로그램 폴더 바로가기가 보인다.
set -euo pipefail
root="${0:A:h:h}"
"$root/scripts/build-app.sh"

dmg="$root/dist/Lipsync.dmg"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
# 서명과 확장 속성이 깨지지 않게 ditto 로 옮긴다.
ditto "$root/dist/Lipsync.app" "$stage/Lipsync.app"
ln -s /Applications "$stage/Applications"
rm -f "$dmg"
hdiutil create -quiet -volname Lipsync -srcfolder "$stage" -fs APFS -format UDZO "$dmg"
hdiutil verify -quiet "$dmg"
echo "완성: $dmg ($(du -h "$dmg" | cut -f1 | tr -d ' '))"
