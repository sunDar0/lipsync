#!/bin/zsh
# 이 맥에서만 쓰는 서명용 인증서를 전용 키체인에 만든다.
# 서명이 매번 같아야 다시 빌드해도 macOS 권한이 유지된다.
set -euo pipefail
dir="${0:A:h:h}/.signing"
chain="$dir/voice-pilot.keychain-db"
[[ -f "$chain" ]] && { echo "이미 있음: $chain"; exit 0; }
mkdir -p "$dir" && chmod 700 "$dir"
umask 077
openssl rand -hex 24 > "$dir/password"
pass="$(<"$dir/password")"
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=Voice Pilot Local" \
  -keyout "$dir/key.pem" -out "$dir/cert.pem" \
  -config <(print -l "[req]" "distinguished_name=dn" "x509_extensions=ext" "[dn]" "[ext]" \
    "keyUsage=critical,digitalSignature" "extendedKeyUsage=critical,codeSigning" "basicConstraints=critical,CA:false") 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$dir/key.pem" -in "$dir/cert.pem" -out "$dir/id.p12" -passout "pass:$pass"
security create-keychain -p "$pass" "$chain"
security set-keychain-settings "$chain"
security import "$dir/id.p12" -k "$chain" -P "$pass" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$pass" "$chain" >/dev/null
rm -f "$dir/key.pem" "$dir/id.p12"
echo "만들었음: $chain"
