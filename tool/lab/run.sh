#!/usr/bin/env bash
# Tasks of the iPhone test lab (.github/workflows/ios-lab.yml). Everything a
# task wants to keep goes into lab-out/, which the workflow uploads.
#
#   smoke  build MDM for the simulator, start it, take a screenshot
set -euo pipefail

task="${1:-smoke}"
root="$PWD"
out="$root/lab-out"
bundle=io.github.yogeshsingh2672000.mdm
mkdir -p "$out"

# The newest iPhone simulator that is installed; prints its UDID.
pick_simulator() {
  xcrun simctl list devices available -j > "$out/simulators.json"
  python3 - "$out/simulators.json" <<'PY'
import json, re, sys
devices = json.load(open(sys.argv[1]))["devices"]
best = None
for runtime, items in devices.items():
    m = re.search(r"iOS-(\d+)-(\d+)", runtime)
    if not m:
        continue
    version = (int(m.group(1)), int(m.group(2)))
    for d in items:
        if d.get("isAvailable") and d["name"].startswith("iPhone"):
            if best is None or version > best[0]:
                best = (version, d["udid"], d["name"])
if best is None:
    sys.exit("no iPhone simulator installed")
print(best[1])
print(f"Simulator: {best[2]}, iOS {best[0][0]}.{best[0][1]}", file=sys.stderr)
PY
}

boot() {
  udid="$(pick_simulator)"
  xcrun simctl boot "$udid" 2>/dev/null || true
  xcrun simctl bootstatus "$udid" -b > /dev/null
  echo "$udid" > "$out/udid.txt"
}

# The app's own log lines (NSLog and Flutter's print) from the last minutes.
save_log() {
  xcrun simctl spawn "$udid" log show --style compact --last "${1:-10m}" \
    --predicate 'process == "Runner"' > "$out/${2:-app-log}.txt" 2>&1 || true
}

shot() {
  xcrun simctl io "$udid" screenshot "$out/$1.png" > /dev/null 2>&1 || true
}

case "$task" in
  smoke)
    flutter --version | tee "$out/flutter-version.txt"
    flutter pub get
    boot
    flutter build ios --simulator --debug 2>&1 | tee "$out/build.txt"
    xcrun simctl install "$udid" build/ios/iphonesimulator/Runner.app
    xcrun simctl launch "$udid" "$bundle"
    sleep 20
    shot home
    save_log 5m
    ;;
  *)
    echo "Unknown task: $task" >&2
    exit 2
    ;;
esac
