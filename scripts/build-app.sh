#!/bin/zsh
# Lipsync.app 을 dist/ 에 만든다.
set -euo pipefail
root="${0:A:h:h}"
"$root/scripts/make-signing-cert.sh"
(cd "$root/brain" && npm ci --silent && npm run --silent check)
(cd "$root/app" && swift build -c release)

app="$root/dist/Lipsync.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/brain"
cp "$root/app/.build/release/Lipsync" "$app/Contents/MacOS/Lipsync"
cp "$root/app/Info.plist" "$app/Contents/Info.plist"
# 아이콘은 app/icon/lips.png 에서 scripts/make-icon.swift 로 만든 것이다. lips-bar.png 는 떠 있는 캐릭터가 쓰는 입술 그림이다.
cp "$root/app/icon/lips-bar.png" "$app/Contents/Resources/lips-bar.png"
cp "$root/app/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
# DMG 창의 바탕 그림. 디스크에 따로 두면 숨김 파일을 보이게 해 둔 맥에서 그 폴더가 창에 보인다. 앱 안에 넣어 두고 가리킨다.
swift "$root/scripts/make-dmg-background.swift" "$app/Contents/Resources/dmg-background.png"
# 이 앱과, 실행 파일에 함께 들어간 패키지들의 라이선스. 설정 > 일반에서 열어 볼 수 있다.
# Node 모듈의 라이선스는 brain/node_modules 의 각 폴더에 그대로 들어 있다.
licenses="$app/Contents/Resources/licenses"
mkdir -p "$licenses"
cp "$root/LICENSE" "$licenses/Lipsync.txt"
for pkg in "$root/app/.build/checkouts"/*(/); do
  for f in "$pkg"/(LICENSE|NOTICE)*(N.); do cp "$f" "$licenses/${pkg:t}-${f:t:r}.txt"; done
  # 하위 폴더에 든 것까지 모은다. 폴더 이름을 파일 이름에 붙여 겹치지 않게 한다.
  for f in "$pkg"/ThirdPartyLicenses/**/*(N.); do
    rel="${f#$pkg/ThirdPartyLicenses/}"
    cp "$f" "$licenses/${pkg:t}-ThirdParty-${${rel:r}//\//-}.txt"
  done
done
cp -R "$root/brain/src" "$root/brain/package.json" "$root/brain/package-lock.json" "$app/Contents/Resources/brain/"
(cd "$app/Contents/Resources/brain" && npm ci --omit=dev --silent)
# 패키지에서 가져온 파일 가운데 읽기 전용인 것이 있다. 그대로 두면 설치한 뒤 "인터넷에서 받음" 표시를 뗄 때 그 파일들에서 거부된다.
chmod -R u+w "$app"

chain="$root/.signing/voice-pilot.keychain-db"
security unlock-keychain -p "$(<"$root/.signing/password")" "$chain"
identity="$(security find-identity -p codesigning "$chain" | awk '/Voice Pilot Local/ {print $2; exit}')"
# codesign 은 검색 목록의 키체인만 본다. 서명하는 동안만 넣었다가 되돌린다.
before=("${(@f)$(security list-keychains -d user | sed -E 's/^ *"(.*)"$/\1/')}")
trap 'security list-keychains -d user -s "${before[@]}"' EXIT
security list-keychains -d user -s "${before[@]}" "$chain"
codesign --force --keychain "$chain" --sign "$identity" --identifier local.voicepilot "$app"
codesign --verify --strict "$app"
echo "완성: $app"
