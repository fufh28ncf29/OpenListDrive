#!/bin/bash
set -euo pipefail
test "$(uname -m)" = arm64
xcodebuild -version
sed "s/grep -v simulator/grep simulator/" mobile/ios/vlc.sh > "$RUNNER_TEMP/sim-vlc.sh"
bash "$RUNNER_TEMP/sim-vlc.sh"
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
fw=$(find core -type d -name '*.framework' | grep 'simulator/' | head -1)
app="$RUNNER_TEMP/OpenListDrive.app"
engine="$app/Frameworks/DriveEngine.framework"
mkdir -p "$engine"
cp mobile/ios/Info.plist "$app/"
vlc="$app/Frameworks/MobileVLCKit.framework"
mkdir -p "$vlc"
cp vlc/MobileVLCKit.framework/{Info.plist,MobileVLCKit} "$vlc/"
xcrun lipo "$vlc/MobileVLCKit" -verify_arch arm64
python3 tests/ios-boot/fixture.py "$app/sample.avi"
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
xcrun --sdk iphonesimulator swiftc "${flags[@]}" -enable-bare-slash-regex -F "$PWD/vlc" -framework MobileVLCKit -Xlinker -rpath -Xlinker @loader_path/Frameworks \
  -framework Security -framework SystemConfiguration -framework CoreFoundation -framework UIKit \
  -framework MobileCoreServices -framework QuickLook -framework AVFoundation -framework AVKit \
  -framework ImageIO -framework WebKit -framework CryptoKit -lsqlite3 -lz -lc++ \
  "$RUNNER_TEMP"/probe-src/*.swift tests/ios-boot/BootProbe.swift -o "$app/OpenListDrive"
codesign -fs - "$vlc"
codesign -fs - "$engine"
codesign -fs - "$app"

echo "Signed arm64 simulator application"
