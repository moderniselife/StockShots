#!/bin/zsh
# Builds build/StockShots.app without opening Xcode.
# Signs with an Apple Development certificate when there is one, so macOS keeps
# the privacy permissions across rebuilds. Ad-hoc builds lose them every time.
# SIGN_IDENTITY picks another certificate. Arguments are passed on to xcodebuild.
set -euo pipefail
cd "${0:A:h}"
IDENTITY=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')}
[[ -z "$IDENTITY" ]] && IDENTITY="-" && echo "No Apple Development certificate: signing ad hoc."
xcodebuild -project StockShots.xcodeproj -scheme StockShots -configuration Release \
  -derivedDataPath build/DerivedData -quiet \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" DEVELOPMENT_TEAM="" "$@" build
rm -rf build/StockShots.app
ditto build/DerivedData/Build/Products/Release/StockShots.app build/StockShots.app
echo "Built $PWD/build/StockShots.app"
