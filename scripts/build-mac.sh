#!/bin/bash
set -eu
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
mkdir -p out/Release out/build
restart=false
case "$#:${1:-}" in
  0:) ;;
  1:--restart) restart=true ;;
  *) echo "Usage: $0 [--restart]" >&2; exit 2 ;;
esac
if [[ -z "${PIONC:-}" ]] && ! command -v pionc >/dev/null && [[ -x ../pion/out/pionc2 ]]; then
  PIONC="$root/../pion/out/pionc2"
  export PION_QBE="${PION_QBE:-$root/../pion/out/qbe}" PION_RT_LIB="${PION_RT_LIB:-$root/../pion/out/libpionrt.a}"
fi
if [[ -z "${SDKROOT:-}" && -d "$(xcode-select -p)/SDKs/MacOSX15.4.sdk" ]]; then
  export SDKROOT="$(xcode-select -p)/SDKs/MacOSX15.4.sdk"
fi
PIONC="${PIONC:-pionc}"
"$PIONC" build --release . -o out/Release/PinShot
echo "build-mac.sh: out/Release/PinShot"

ver=$(sed -n 's/^let app_version : String = "\(.*\)"$/\1/p' "$root/src/main.pion")
destination="$root/out/build/PinShot.app"
work=$(mktemp -d "$root/out/build/.pinshot.XXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/PinShot.app"
identity=${PINSHOT_SIGN_IDENTITY:-}
if [[ -z "$identity" && -f "$destination/Contents/Resources/signing-identity" ]]; then
  IFS= read -r identity < "$destination/Contents/Resources/signing-identity"
fi
if [[ -z "${PINSHOT_SIGN_IDENTITY:-}" && ( -z "$identity" || "$identity" == - ) ]]; then
  identities=$(security find-identity -v -p codesigning | awk '/"Apple Development:/ {print $2}')
  if [[ -n "$identities" && "$identities" != *$'\n'* ]]; then
    identity=$identities
  fi
fi
identity=${identity:--}
if [[ "$identity" == - ]]; then
  echo "Using ad-hoc signing. macOS may request permission again after code changes." >&2
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$root/out/Release/PinShot" "$app/Contents/MacOS/PinShot"
chmod +x "$app/Contents/MacOS/PinShot"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>PinShot</string>
  <key>CFBundleIdentifier</key><string>io.github.pengx17.PinShot</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>PinShot</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${ver:-1.0.0}</string>
  <key>CFBundleVersion</key><string>${ver:-1.0.0}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

export PINSHOT_ROOT="$root"
# shellcheck source=packaging/macos/bundle.sh
source "$root/packaging/macos/bundle.sh"
app_bundle "$app"
cp "$root/packaging/macos/resign.sh" "$app/Contents/Resources/"
printf '%s\n' "$identity" > "$app/Contents/Resources/signing-identity"
codesign --force --deep --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
if "$restart"; then
  executable="$destination/Contents/MacOS/PinShot"
  pid=$(ps -axo pid=,comm= | awk -v app="$executable" '{ pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if ($0 == app) print pid; }')
  if [[ -n "$pid" ]]; then
    "$executable" --quit
    for ((i=0; i<100; i++)); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "$pid" 2>/dev/null; then echo "PinShot is still running" >&2; exit 1; fi
  fi
fi
if [[ -d "$destination" ]]; then mv "$destination" "$work/previous.app"; fi
if ! mv "$app" "$destination"; then
  if [[ -d "$work/previous.app" ]]; then mv "$work/previous.app" "$destination"; fi
  exit 1
fi
app="$destination"
if "$restart"; then open "$app" --args --start; fi
rm -f "$root/out/build/PinShot-mac.zip" "$root/out/build/PinShot-mac.dmg"
(cd "$root/out/build" && ditto -c -k --sequesterRsrc --keepParent PinShot.app PinShot-mac.zip)
dmg_stage="$work/dmg"
mkdir "$dmg_stage"
ditto "$app" "$dmg_stage/PinShot.app"
ln -s /Applications "$dmg_stage/Applications"
hdiutil create -volname "PinShot" -srcfolder "$dmg_stage" -ov -format UDZO -imagekey zlib-level=9 "$root/out/build/PinShot-mac.dmg" >/dev/null
echo "build-mac.sh: out/build/PinShot-mac.dmg ($(wc -c < "$root/out/build/PinShot-mac.dmg") bytes), PinShot-mac.zip ($(wc -c < "$root/out/build/PinShot-mac.zip") bytes)"
