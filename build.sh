#!/bin/bash
# Builds build/NotiPet.app with swiftc (Xcode not required — Command Line Tools are enough).
#   ./build.sh          # build
#   ./build.sh --run    # build and launch
#   ./build.sh release  # universal (Apple Silicon + Intel), ad-hoc signed → dist/NotiPet-<version>.zip
set -euo pipefail
cd "$(dirname "$0")"

OUT="build/NotiPet.app"
SDK=$(xcrun --sdk macosx --show-sdk-path)
RELEASE=0
[[ "${1:-}" == "release" ]] && RELEASE=1
if (( RELEASE )); then ARCHS=(arm64 x86_64); else ARCHS=("$(uname -m)"); fi
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' NotiPet/App/Info.plist)

# Assemble and sign outside the project folder: iCloud Drive adds Finder xattrs
# to new files, and codesign refuses to sign bundles that have them.
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/NotiPet.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Compile a copy outside iCloud Drive: if iCloud touches a source file mid-build,
# swiftc fails with "modified during the build". Vendor/LighthouseSDK is the 등대 SDK.
SRC="$STAGE/src"
mkdir -p "$SRC"
ditto NotiPet "$SRC/NotiPet"
ditto Vendor "$SRC/Vendor"

BINARIES=()
for ARCH in "${ARCHS[@]}"; do
  find "$SRC" -name '*.swift' -print0 | xargs -0 swiftc \
    -sdk "$SDK" -target "$ARCH-apple-macosx14.0" -O \
    -framework AppKit -framework AVFoundation -framework CoreGraphics \
    -framework ServiceManagement -framework Network -framework ApplicationServices -framework IOKit \
    -o "$STAGE/NotiPet-$ARCH"
  BINARIES+=("$STAGE/NotiPet-$ARCH")
done
lipo -create "${BINARIES[@]}" -output "$APP/Contents/MacOS/NotiPet"

cp NotiPet/App/Info.plist "$APP/Contents/Info.plist"
iconutil -c icns NotiPet/Resources/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

# Sign with the local "NotiPet Dev" certificate if it exists: its identity stays the same
# across rebuilds, so the Accessibility permission keeps working. Without it we fall back to
# an ad-hoc signature, which changes every build (permission must be re-granted each time).
# Release builds are ad-hoc signed: the local certificate means nothing on other Macs.
IDENTITY="${NOTIPET_SIGN_IDENTITY:-NotiPet Dev}"
# Made before the rename to NotiPet: still a stable identity, so keep using it.
if ! security find-certificate -c "$IDENTITY" >/dev/null 2>&1 && security find-certificate -c "AlarmPet Dev" >/dev/null 2>&1; then
  IDENTITY="AlarmPet Dev"
fi
if (( RELEASE )); then
  codesign --force --sign - --identifier com.sonbumsu.notipet "$APP"
elif security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
  codesign --force --sign "$IDENTITY" --identifier com.sonbumsu.notipet "$APP"
else
  echo "⚠️  '$IDENTITY' 인증서가 없어 ad-hoc 서명합니다 (빌드마다 손쉬운 사용 권한을 다시 줘야 해요)"
  echo "    한 번만 ./scripts/setup-signing.sh 를 실행하면 해결돼요."
  codesign --force --sign - --identifier com.sonbumsu.notipet "$APP"
fi

if (( RELEASE )); then
  # build/NotiPet.app (the locally signed dev build) is left untouched.
  mkdir -p dist
  ZIP="dist/NotiPet-$VERSION.zip"
  rm -f "$ZIP"
  codesign --verify --strict "$APP"
  ditto -c -k --keepParent --noextattr --noqtn "$APP" "$ZIP"   # zip the clean staged copy
  echo "📦 $ZIP"
  shasum -a 256 "$ZIP"
  exit 0
fi

mkdir -p build
rm -rf "$OUT"
ditto "$APP" "$OUT"
echo "✅ $OUT"

if [[ "${1:-}" == "--run" ]]; then
  pkill -x NotiPet 2>/dev/null || true
  pkill -x AlarmPet 2>/dev/null || true   # the app's old name
  open "$OUT"
fi
