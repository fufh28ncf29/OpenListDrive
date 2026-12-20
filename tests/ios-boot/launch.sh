#!/bin/bash
set -euo pipefail
app="$RUNNER_TEMP/OpenListDrive.app"
bundle=io.openlistdrive.mobile
if [[ $1 == install ]]; then
  id=$(xcrun simctl list devices available -j | python3 -c 'import sys,json
devices=json.load(sys.stdin)["devices"]
phones=[d for k in sorted(devices,reverse=True) if ".iOS-" in k for d in devices[k] if d["name"].startswith("iPhone")]
print(next((d["udid"] for d in phones if d["name"] == "iPhone 17 Pro Max"), phones[0]["udid"]))')
  xcrun simctl boot "$id"

  echo "SIM_UDID=$id" >> "$GITHUB_ENV"
  # Retry while launchd and the app installer initialize. Some runtimes
  # continue migrating unrelated system services after apps can launch.
  for i in {1..35}; do
    if xcrun simctl install "$id" "$app"; then exit 0; fi
    sleep 3
  done
  exit 1
fi
id=$SIM_UDID
data=$(xcrun simctl get_app_container "$id" "$bundle" data)
dir="$data/Library/Application Support"
cycle=$1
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

