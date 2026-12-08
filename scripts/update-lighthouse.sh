#!/bin/zsh
# 등대(Lighthouse) SDK 소스를 Vendor/LighthouseSDK 로 복사한다.
#   ./scripts/update-lighthouse.sh [등대 저장소 경로=../등대]
# 노티펫만 내려받아도 빌드되도록 SDK를 저장소 안에 둔다 (https://github.com/sonbumsu/Deungdae).
set -euo pipefail
cd "$(dirname "$0")/.."

SRC="${1:-../등대}/Packages/LighthouseSDK/Sources/LighthouseSDK"
DEST="Vendor/LighthouseSDK"
[[ -d "$SRC" ]] || { echo "SDK 폴더가 없어요: $SRC"; exit 1; }

rm -rf "$DEST"
mkdir -p "$DEST"
cp "$SRC"/*.swift "$DEST/"
COMMIT=$(git -C "$SRC" rev-parse --short HEAD 2>/dev/null || echo "?")
echo "Deungdae $COMMIT 의 Packages/LighthouseSDK/Sources/LighthouseSDK 복사본. 직접 고치지 말고 scripts/update-lighthouse.sh 로 다시 복사한다." > "$DEST/SOURCE.txt"
echo "복사함: $SRC → $DEST (Deungdae $COMMIT)"
