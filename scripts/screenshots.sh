#!/usr/bin/env bash
# Renders every screen of the iPhone and Watch apps in the Simulator using demo data,
# writing PNGs to docs/screenshots/. Run on macOS with Xcode and XcodeGen installed.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT=docs/screenshots
DD=build/screenshots
BUNDLE=com.strasserco.squawk
mkdir -p "$OUT"

[ -d Squawk.xcodeproj ] || xcodegen generate

PHONE=$(python3 scripts/pick_sim.py iOS "iPhone 16 Pro" "iPhone 17 Pro" "iPhone 16" "iPhone")
WATCH=$(python3 scripts/pick_sim.py watchOS "Apple Watch Series 10 (46mm)" "Apple Watch Series 11 (46mm)" "Apple Watch Series" "Apple Watch")
echo "iPhone simulator: $PHONE"
echo "Watch simulator:  $WATCH"

build() { # scheme destination-id
  xcodebuild build -project Squawk.xcodeproj -scheme "$1" -configuration Debug \
    -destination "id=$2" -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO -quiet
}

shoot() { # device bundle-id screen file
  xcrun simctl terminate "$1" "$2" >/dev/null 2>&1 || true
  xcrun simctl launch "$1" "$2" -demo -screen "$3" >/dev/null
  sleep 7
  xcrun simctl io "$1" screenshot "$OUT/$4.png" >/dev/null
  echo "  captured $4"
}

prep() { # device
  xcrun simctl boot "$1" 2>/dev/null || true
  xcrun simctl bootstatus "$1" -b >/dev/null
  xcrun simctl ui "$1" appearance light 2>/dev/null || true
  xcrun simctl status_bar "$1" override --time "9:41" --batteryState charged --batteryLevel 100 \
    --cellularMode active --cellularBars 4 --wifiBars 3 2>/dev/null || true
}

echo "Building iPhone app…"
build Squawk "$PHONE"
prep "$PHONE"
xcrun simctl install "$PHONE" "$DD/Build/Products/Debug-iphonesimulator/Squawk.app"
for s in list channel talking add settings onboarding; do shoot "$PHONE" "$BUNDLE" "$s" "iphone-$s"; done

echo "Building Watch app…"
build SquawkWatch "$WATCH"
prep "$WATCH"
xcrun simctl install "$WATCH" "$DD/Build/Products/Debug-watchsimulator/Squawk.app"
for s in list channel talking; do shoot "$WATCH" "$BUNDLE.watchkitapp" "$s" "watch-$s"; done

ls -la "$OUT"
