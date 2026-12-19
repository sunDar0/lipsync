#!/bin/zsh
# 다른 맥에 옮겨 설치할 dist/Lipsync.dmg 를 만든다.
# 열면 앱과 응용 프로그램 폴더 바로가기가 큰 아이콘으로 나란히 보이고, 끌어다 놓으라는 화살표가 그려져 있다.
set -euo pipefail
root="${0:A:h:h}"
"$root/scripts/build-app.sh"

dmg="$root/dist/Lipsync.dmg"
work="$(mktemp -d)"
stage="$work/stage"
mount=""
trap '[[ -n "$mount" ]] && hdiutil detach -quiet "$mount" 2>/dev/null; rm -rf "$work"' EXIT
mkdir -p "$stage"
# 서명과 확장 속성이 깨지지 않게 ditto 로 옮긴다.
ditto "$root/dist/Lipsync.app" "$stage/Lipsync.app"
ln -s /Applications "$stage/Applications"

# 창 모양은 Finder 가 디스크 안에 적어 두는 것이라, 쓸 수 있는 디스크로 먼저 만들어 꾸민 뒤 압축한다.
hdiutil create -quiet -volname Lipsync -srcfolder "$stage" -fs HFS+ -format UDRW "$work/rw.dmg"
mount="$(hdiutil attach -readwrite -noverify -noautoopen "$work/rw.dmg" | awk -F'\t' '/\/Volumes\// {print $3}')"
osascript <<APPLESCRIPT
tell application "Finder"
  tell disk "${mount:t}"
    open
    set w to container window
    set current view of w to icon view
    set toolbar visible of w to false
    set statusbar visible of w to false
    set pathbar visible of w to false
    -- 제목 막대 높이만큼 더한다.
    set bounds of w to {200, 140, 800, 548}
    set o to icon view options of w
    set arrangement of o to not arranged
    set icon size of o to 112
    set text size of o to 13
    -- 바탕 그림은 앱 안에 들어 있다(build-app.sh). 디스크에는 앱과 바로가기만 둔다.
    set background picture of o to file "Lipsync.app:Contents:Resources:dmg-background.png"
    set position of item "Lipsync.app" of w to {160, 200}
    set position of item "Applications" of w to {440, 200}
    update without registering applications
    delay 1
    close
  end tell
end tell
APPLESCRIPT
# 시스템이 만든 기록 폴더를 지운다. 남기면 숨김 파일을 보이게 해 둔 맥에서 창에 보인다.
rm -rf "$mount/.fseventsd" "$mount/.Trashes"
sync
hdiutil detach -quiet "$mount"
mount=""
rm -f "$dmg"
hdiutil convert -quiet "$work/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$dmg"
hdiutil verify -quiet "$dmg"
# DMG 파일 자체에도 앱 아이콘을 입힌다. 파일 내용이 아니라 이 맥의 파일 속성에 붙는 것이라, 내려받은 파일에는 따라가지 않는다.
osascript -l JavaScript -e 'ObjC.import("AppKit"); function run(a) { return $.NSWorkspace.sharedWorkspace.setIconForFileOptions($.NSImage.alloc.initWithContentsOfFile(a[0]), a[1], 0) }' \
  "$root/app/AppIcon.icns" "$dmg" >/dev/null
echo "완성: $dmg ($(du -h "$dmg" | cut -f1 | tr -d ' '))"
