#!/bin/bash
set -euo pipefail
mkdir -p out mobile/android/src/main/assets
cp mobile/LICENSE core/versions.txt mobile/android/src/main/assets/
gradle --no-daemon -p mobile/android testDebugUnitTest assembleDebug
cp "$(find mobile/android/build/outputs/apk/debug -name '*.apk' -print -quit)" out/OpenListDrive-arm64-debug.apk
tools=$(ls -d "$ANDROID_HOME"/build-tools/35.* | tail -1)
"$tools/apksigner" verify --verbose out/*.apk
"$tools/aapt" dump permissions out/*.apk | tee permissions.txt
! grep -E 'READ_MEDIA|READ_EXTERNAL_STORAGE|WRITE_EXTERNAL_STORAGE|MANAGE_EXTERNAL_STORAGE' permissions.txt
unzip -Z1 out/*.apk | grep 'lib/arm64-v8a/.*\.so'
(cd out && sha256sum *.apk > SHA256SUMS)
