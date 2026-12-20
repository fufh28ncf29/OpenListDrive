#!/bin/bash
set -euo pipefail
test "$(uname -m)" = arm64
xcodebuild -version
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
fw=$(find core -type d -name '*.framework' | grep 'simulator/' | head -1)
app="$RUNNER_TEMP/OpenListDrive.app"
engine="$app/Frameworks/DriveEngine.framework"
mkdir -p "$engine"
cp mobile/ios/Info.plist "$app/"
sed -n '/^<?xml version=/,/^<\/dict><\/plist>$/p' mobile/ios/build.sh > "$engine/Info.plist"
for plist in "$app/Info.plist" "$engine/Info.plist"; do
  plutil -replace CFBundleSupportedPlatforms.0 -string iPhoneSimulator "$plist"
done
flags=(-target arm64-apple-ios17.0-simulator -sdk "$sdk" -swift-version 5 -Osize -whole-module-optimization -D LIVE_CONTAINER)
xcrun --sdk iphonesimulator swiftc "${flags[@]}" -emit-library -module-name DriveEngine \
  -Xlinker -install_name -Xlinker @rpath/DriveEngine.framework/DriveEngine \
  -F "$(dirname "$fw")" -framework Openlistlib -framework Security -framework SystemConfiguration \
  -framework CoreFoundation -framework UIKit -framework MobileCoreServices -lsqlite3 -lresolv -lz -lc++ \
  mobile/ios/Core/Engine.swift -o "$engine/DriveEngine"
# Compile a test-only copy without the production entry point.
mkdir -p "$RUNNER_TEMP/probe-src"
cp mobile/ios/*.swift "$RUNNER_TEMP/probe-src/"
sed -i '' '/^@main$/d' "$RUNNER_TEMP/probe-src/App.swift"
xcrun --sdk iphonesimulator swiftc "${flags[@]}" -enable-bare-slash-regex \
  -framework Security -framework SystemConfiguration -framework CoreFoundation -framework UIKit \
  -framework MobileCoreServices -framework QuickLook -framework AVFoundation -framework AVKit \
  -framework ImageIO -framework WebKit -framework CryptoKit -lsqlite3 -lz -lc++ \
  "$RUNNER_TEMP"/probe-src/*.swift tests/ios-boot/BootProbe.swift -o "$app/OpenListDrive"
codesign -fs - "$engine"
codesign -fs - "$app"
id=$(xcrun simctl list devices available -j | python3 -c 'import sys,json
devices=json.load(sys.stdin)["devices"]
phones=[d for k in sorted(devices,reverse=True) if ".iOS-" in k for d in devices[k] if d["name"].startswith("iPhone")]
print(phones[0]["udid"])')
xcrun simctl boot "$id"
xcrun simctl bootstatus "$id" -b
bundle=io.openlistdrive.mobile
xcrun simctl install "$id" "$app"
data=$(xcrun simctl get_app_container "$id" "$bundle" data)
dir="$data/Library/Application Support"
for cycle in first restart; do
  rm -f "$dir/probe.ok"
  xcrun simctl launch "$id" "$bundle"
  for i in {1..90}; do
    if [[ -f "$dir/probe.ok" ]]; then break; fi
    sleep 1
  done
  grep -F '[Engine]' "$dir/OpenListDrive/Logs/openlistdrive-ios.log" | tail -24 || true
  test "$(cat "$dir/probe.ok")" = ready
  echo "$cycle: DriveEngine dlopen, database, loopback and /api/me admin verified"
  xcrun simctl terminate "$id" "$bundle"
done
