#!/bin/zsh
# Builds build/Glide.app. Usage: ./build.sh [--install]   (--install copies it to ~/Applications)
#
# Signing: macOS ties Accessibility / Screen Recording permission to the app's signature. An ad-hoc
# signature changes every build, so permissions would reset each time. Instead we sign with a private,
# self-made key kept in signing/glide.keychain-db (never committed), so the identity stays the same.
set -euo pipefail
cd "$(dirname "$0")"
APP=build/Glide.app
SIGN_DIR=$PWD/signing
KC=$SIGN_DIR/glide.keychain-db
NAME="Glide Local Signing"

make_identity() {
  mkdir -p "$SIGN_DIR"; chmod 700 "$SIGN_DIR"
  cat > "$SIGN_DIR/cert.cnf" <<'EOF'
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=Glide Local Signing
[ext]
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
basicConstraints=critical,CA:false
EOF
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$SIGN_DIR/key.pem" -out "$SIGN_DIR/cert.pem" \
    -days 3650 -config "$SIGN_DIR/cert.cnf" 2>/dev/null
  local pw; pw=$(openssl rand -hex 16); print -n "$pw" > "$SIGN_DIR/keychain.pw"
  chmod 600 "$SIGN_DIR/keychain.pw" "$SIGN_DIR/key.pem"
  openssl pkcs12 -export -legacy -inkey "$SIGN_DIR/key.pem" -in "$SIGN_DIR/cert.pem" -out "$SIGN_DIR/id.p12" \
    -passout pass:"$pw" -name "$NAME" 2>/dev/null \
  || openssl pkcs12 -export -inkey "$SIGN_DIR/key.pem" -in "$SIGN_DIR/cert.pem" -out "$SIGN_DIR/id.p12" \
    -passout pass:"$pw" -name "$NAME"
  security create-keychain -p "$pw" "$KC"
  security set-keychain-settings "$KC"
  security unlock-keychain -p "$pw" "$KC"
  security import "$SIGN_DIR/id.p12" -k "$KC" -P "$pw" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$pw" "$KC" >/dev/null
}

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 \
  -framework AppKit -framework SwiftUI -framework ScreenCaptureKit -framework Speech \
  -framework AVFoundation -framework Contacts -framework Carbon -framework ApplicationServices \
  -framework IOKit -framework SystemConfiguration -framework CryptoKit \
  Sources/*.swift -o "$APP/Contents/MacOS/Glide" 2> >(grep -E "error" >&2 || true)
cp Info.plist "$APP/Contents/Info.plist"
cp Assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R Remote "$APP/Contents/Resources/Remote"   # Glide Remote web app (served on 127.0.0.1 only)

[[ -f "$KC" ]] || make_identity
security unlock-keychain -p "$(cat "$SIGN_DIR/keychain.pw")" "$KC"
# codesign only finds identities in the user's keychain search list: add ours briefly, then put the list back.
ORIG=(${(f)"$(security list-keychains -d user | tr -d '"' | sed 's/^ *//')"})
restore() { security list-keychains -d user -s "${ORIG[@]}"; }
trap restore EXIT
security list-keychains -d user -s "${ORIG[@]}" "$KC"
codesign --force --sign "$NAME" --identifier local.glide.app "$APP"
restore; trap - EXIT
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  # Quit a running copy first so the new one is what opens.
  pkill -x Glide 2>/dev/null && sleep 0.5 || true
  rm -rf ~/Applications/Glide.app
  cp -R "$APP" ~/Applications/Glide.app
  echo "Installed ~/Applications/Glide.app"
fi
