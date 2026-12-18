#!/bin/bash
set -euo pipefail
# Prefer the latest installed stable 27.x SDK for iPhone Duo window resizing.
for xcode in /Applications/Xcode_27*.app; do
  if [[ -d "$xcode" && "$xcode" != *beta* ]]; then export DEVELOPER_DIR="$xcode/Contents/Developer"; fi
done
xcodebuild -version
swiftc -enable-bare-slash-regex mobile/ios/Library.swift mobile/tests/LibraryTest.swift -o /tmp/drive-tests
/tmp/drive-tests
mkdir -p out Payload/OpenListDrive.app
app=Payload/OpenListDrive.app
cp mobile/ios/Info.plist "$app/"
cp mobile/LICENSE core/versions.txt "$app/"
plutil -replace CFBundleVersion -string "${GITHUB_RUN_NUMBER:-1}" "$app/Info.plist"
plutil -lint "$app/Info.plist"
if [[ ! -f Resources/AppIcon.icns ]]; then
  swift scripts/generate_icon.swift Resources/AppIcon.icns
fi
for icon in 120:60x60@2x 180:60x60@3x 152:76x76@2x; do
  sips -s format png -z "${icon%:*}" "${icon%:*}" Resources/AppIcon.icns --out "$app/AppIcon${icon#*:}.png"
done
fw=$(find core -type d -name '*.framework' | grep '/ios-arm64/' | head -1)
test -n "$fw"
xcrun --sdk iphoneos swiftc -target arm64-apple-ios17.0 -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" \
  -swift-version 5 -enable-bare-slash-regex -Osize -whole-module-optimization \
  -F "$(dirname "$fw")" -framework Openlistlib -framework Security -framework SystemConfiguration \
  -framework CoreFoundation -framework UIKit -framework MobileCoreServices -framework QuickLook \
  -framework AVFoundation -framework AVKit -framework ImageIO -framework WebKit -framework CryptoKit \
  -lsqlite3 -lresolv -lz -lc++ \
  -Xlinker -no_adhoc_codesign mobile/ios/*.swift -o "$app/OpenListDrive"
xcrun lipo "$app/OpenListDrive" -verify_arch arm64
otool -L "$app/OpenListDrive"
if otool -L "$app/OpenListDrive" | grep -E 'Openlistlib.framework|@rpath/[^ ]+\.framework'; then exit 1; fi
if codesign -dv "$app/OpenListDrive" 2>/dev/null; then codesign --remove-signature "$app/OpenListDrive"; fi
zip -qry out/OpenListDrive-unsigned.ipa Payload
python3 mobile/tests/ipa.py out/OpenListDrive-unsigned.ipa
# Exercise a changed bundle ID and a new local signature in a disposable copy.
# Do not put this signature or any certificate into the distributable archive.
check_dir=$(mktemp -d)
ditto "$app" "$check_dir/Drive.app"
plutil -replace CFBundleIdentifier -string "test.resign.drive" "$check_dir/Drive.app/Info.plist"
codesign --force --sign - --timestamp=none "$check_dir/Drive.app"
codesign --verify --verbose=2 "$check_dir/Drive.app"
codesign -dvv "$check_dir/Drive.app" 2>&1 | grep -Fx 'Identifier=test.resign.drive'

(cd out && shasum -a 256 *.ipa > SHA256SUMS)

# Also build a pure-Swift LITE client IPA (ZERO Go runtime / ZERO Openlistlib)
# Guaranteed 100% compatible with LiveContainer (which crashes on Go c-archive __mod_init_func during dlopen)!
mkdir -p out-lite PayloadLite/OpenListDrive.app
lite_app=PayloadLite/OpenListDrive.app
cp mobile/ios/Info.plist "$lite_app/"
cp mobile/LICENSE "$lite_app/"
plutil -replace CFBundleVersion -string "${GITHUB_RUN_NUMBER:-1}" "$lite_app/Info.plist"
plutil -replace CFBundleDisplayName -string "OpenList Lite" "$lite_app/Info.plist"
plutil -replace CFBundleIdentifier -string "io.openlistdrive.mobile.lite" "$lite_app/Info.plist"
plutil -lint "$lite_app/Info.plist"
for icon in 120:60x60@2x 180:60x60@3x 152:76x76@2x; do
  sips -s format png -z "${icon%:*}" "${icon%:*}" Resources/AppIcon.icns --out "$lite_app/AppIcon${icon#*:}.png"
done
xcrun --sdk iphoneos swiftc -target arm64-apple-ios17.0 -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" \
  -swift-version 5 -enable-bare-slash-regex -Osize -whole-module-optimization -D LITE_CLIENT \
  -framework Security -framework SystemConfiguration \
  -framework CoreFoundation -framework UIKit -framework MobileCoreServices -framework QuickLook \
  -framework AVFoundation -framework AVKit -framework ImageIO -framework WebKit -framework CryptoKit \
  -lsqlite3 -lz -lc++ \
  -Xlinker -no_adhoc_codesign mobile/ios/*.swift -o "$lite_app/OpenListDrive"
xcrun lipo "$lite_app/OpenListDrive" -verify_arch arm64
if otool -L "$lite_app/OpenListDrive" | grep -E 'Openlistlib.framework|@rpath/[^ ]+\.framework'; then exit 1; fi
if codesign -dv "$lite_app/OpenListDrive" 2>/dev/null; then codesign --remove-signature "$lite_app/OpenListDrive"; fi
rm -rf out-lite/OpenListDrive-lite-unsigned.ipa PayloadLite_tmp
mkdir -p PayloadLite_tmp/Payload
mv "$lite_app" PayloadLite_tmp/Payload/OpenListDrive.app
(cd PayloadLite_tmp && zip -qry ../out-lite/OpenListDrive-lite-unsigned.ipa Payload)
rm -rf PayloadLite PayloadLite_tmp
python3 mobile/tests/ipa.py out-lite/OpenListDrive-lite-unsigned.ipa
(cd out-lite && shasum -a 256 *.ipa > SHA256SUMS)
