#!/bin/zsh
# Voice Pilot.app 을 dist/ 에 만든다.
set -euo pipefail
root="${0:A:h:h}"
"$root/scripts/make-signing-cert.sh"
(cd "$root/brain" && npm ci --silent && npm run --silent check)
(cd "$root/app" && swift build -c release)

app="$root/dist/Voice Pilot.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/brain"
cp "$root/app/.build/release/VoicePilot" "$app/Contents/MacOS/VoicePilot"
cp "$root/app/Info.plist" "$app/Contents/Info.plist"
cp -R "$root/brain/src" "$root/brain/package.json" "$root/brain/package-lock.json" "$app/Contents/Resources/brain/"
(cd "$app/Contents/Resources/brain" && npm ci --omit=dev --silent)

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
