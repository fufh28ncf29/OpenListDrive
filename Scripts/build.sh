#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/build/OpenList Drive.app"

mkdir -p build
if [[ -n "${TEAM_ID:-}" ]]; then
    xcodebuild -project OpenListDrive.xcodeproj -target "OpenList Drive" -configuration Release \
        DEVELOPMENT_TEAM="$TEAM_ID" CONFIGURATION_BUILD_DIR="$PWD/build" build
else
    echo 'Local ad hoc build. Finder requires a provisioned Xcode build.'
    stage=$(mktemp -d /tmp/openlistdrive.XXXXXXXX)
    trap 'rm -rf "$stage"' EXIT
    app="$stage/OpenList Drive.app"
    provider="$app/Contents/PlugIns/DriveProvider.appex"
    mkdir -p "$app/Contents/MacOS" "$provider/Contents/MacOS"
    cp App/Info.plist "$app/Contents/"
    cp Provider/Info.plist "$provider/Contents/"
    flags=(-module-cache-path "$PWD/build/cache" -target "$(uname -m)-apple-macos14.0" -swift-version 5)
    swiftc "${flags[@]}" -application-extension -parse-as-library -module-name DriveProvider \
        Shared/*.swift Provider/*.swift -Xlinker -e -Xlinker _NSExtensionMain -o "$provider/Contents/MacOS/DriveProvider"
    swiftc "${flags[@]}" -module-name DriveApp Shared/*.swift App/*.swift -o "$app/Contents/MacOS/OpenList Drive"
    codesign --force --sign - "$provider"
    codesign --force --sign - "$app"
fi
codesign --verify --deep --strict "$app"
if [[ -n "${stage:-}" ]]; then
    ditto --norsrc "$app" "build/OpenList Drive.app"
    ditto -c -k --keepParent "$app" build/OpenListDrive-Preview.zip
fi
imageDir=$(mktemp -d /tmp/openlistimage.XXXXXXXX)
trap 'rm -rf "$imageDir"; if [[ -n "${stage:-}" ]]; then rm -rf "$stage"; fi' EXIT
mkdir "$imageDir/volume"
ditto --norsrc "$app" "$imageDir/volume/OpenList Drive.app"
ln -s /Applications "$imageDir/volume/Applications"
hdiutil makehybrid -hfs -hfs-volume-name "OpenList Drive Preview" -o "$imageDir/source.dmg" "$imageDir/volume"
hdiutil convert "$imageDir/source.dmg" -format UDZO -ov -o build/OpenListDrive.dmg
hdiutil verify build/OpenListDrive.dmg
