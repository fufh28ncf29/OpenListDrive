#!/bin/bash
set -euo pipefail
mkdir -p out mobile/android/src/main/assets
cp mobile/PLAYBACK.txt mobile/LICENSE core/versions.txt mobile/android/src/main/assets/
mkdir -p mobile/android/src/androidTest/assets
if [[ ${GITHUB_ACTIONS:-} == true ]] && ! command -v ffmpeg >/dev/null; then
  sudo apt-get update -qq
  sudo apt-get install -y --no-install-recommends ffmpeg
fi
# Generated in test assets only, never in the distributed app.
if command -v ffmpeg >/dev/null; then
  ffmpeg -hide_banner -loglevel error -f lavfi -i "testsrc2=size=480x216:rate=12" -t 45 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -movflags +faststart -y mobile/android/src/androidTest/assets/fixture.mp4
  ffmpeg -hide_banner -loglevel error -y -i mobile/android/src/androidTest/assets/fixture.mp4 -t 20 -c copy mobile/android/src/androidTest/assets/fixture.mkv
  gradle --no-daemon -p mobile/android testDebugUnitTest assembleDebug assembleDebugAndroidTest
else
  gradle --no-daemon -p mobile/android testDebugUnitTest assembleDebug
fi
cp "$(find mobile/android/build/outputs/apk/debug -name '*.apk' -print -quit)" "out/OpenListDrive-0.3.3-b${GITHUB_RUN_NUMBER:-local}-arm64.apk"
tools=$(ls -d "$ANDROID_HOME"/build-tools/35.* | tail -1)
"$tools/apksigner" verify --verbose out/*.apk
"$tools/aapt" dump badging out/*.apk > badging.txt
grep "versionName='0.3.3'" badging.txt
"$tools/aapt" dump xmltree out/*.apk AndroidManifest.xml > manifest.txt
grep -F 'PlaybackActivity' manifest.txt
unzip -p out/*.apk 'classes*.dex' | strings > dex-strings.txt
for required in PlaybackActivity LocalIndex AlbumScanner; do
    grep -m1 -F "/$required;" dex-strings.txt
done
"$tools/aapt" dump permissions out/*.apk | tee permissions.txt
! grep -E 'READ_MEDIA|READ_EXTERNAL_STORAGE|WRITE_EXTERNAL_STORAGE|MANAGE_EXTERNAL_STORAGE' permissions.txt
unzip -Z1 out/*.apk | grep 'lib/arm64-v8a/.*\.so'
(cd out && sha256sum *.apk > SHA256SUMS)
