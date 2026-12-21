#!/usr/bin/env bash
# Tasks of the iPhone test lab (.github/workflows/ios-lab.yml). Everything a
# task wants to keep goes into lab-out/, which the workflow uploads.
#
#   smoke  build MDM for the simulator, start it, take screenshots (also of Share to MDM links)
#   remux  test streams through MDM's downloader and MP4 converter, checked by AVFoundation
#   parts  MDM's iPhone-only parts inside the app (integration_test/iphone_parts_test.dart)
#   background  downloads going on in iOS's background downloader (iphone_background_test.dart)
#   ui     MDM used through its screens: paste, pick a quality, download (iphone_ui_test.dart)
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

# Python and yt-dlp for the app (tool/ci/pack_python.sh).
pack_python() {
  bash tool/ci/pack_python.sh > "$out/pack-python.txt" 2>&1 || { tail -50 "$out/pack-python.txt"; exit 1; }
  # shellcheck disable=SC1091
  source build/python/env.sh
}

shot() {
  xcrun simctl io "$udid" screenshot "$out/$1.png" > /dev/null 2>&1 || true
}

case "$task" in
  smoke)
    flutter --version | tee "$out/flutter-version.txt"
    flutter pub get
    boot
    pack_python
    flutter build ios --simulator --debug 2>&1 | tee "$out/build.txt"
    xcrun simctl install "$udid" build/ios/iphonesimulator/Runner.app
    xcrun simctl launch "$udid" "$bundle"
    sleep 20
    shot home
    if xcrun simctl spawn "$udid" launchctl list | grep -q "$bundle"; then
      echo "MDM is running 20 s after launch" | tee "$out/running.txt"
    else
      echo "MDM is NOT running 20 s after launch" | tee "$out/running.txt"
    fi
    data="$(xcrun simctl get_app_container "$udid" "$bundle" data 2>/dev/null || true)"
    cp "$data/Library/Application Support/mdm/python/python.log" "$out/python-log.txt" 2>/dev/null || true
    cp ~/Library/Logs/DiagnosticReports/Runner* "$out/" 2>/dev/null || true
    # Share to MDM: the extension is inside, and the link it opens works
    # with MDM running and with MDM closed.
    ls build/ios/iphonesimulator/Runner.app/PlugIns > "$out/plugins.txt" 2>&1 || true
    link="mdm://add?url=https%3A%2F%2Ftest-streams.mux.dev%2Fx36xhzz%2Fx36xhzz.m3u8"
    xcrun simctl openurl "$udid" "$link"
    sleep 15
    shot shared-running
    xcrun simctl terminate "$udid" "$bundle" || true
    sleep 2
    xcrun simctl openurl "$udid" "$link"
    sleep 25
    shot shared-closed
    save_log 5m
    ;;
  parts|background|ui)
    # In-app checks: integration_test/iphone_<task>_test.dart.
    flutter pub get > /dev/null
    boot
    pack_python
    status=0
    flutter test "integration_test/iphone_${task}_test.dart" -d "$udid" > "$out/$task.txt" 2>&1 || status=1
    save_log 30m
    grep -A400 "LAB " "$out/$task.txt" | head -300 || true
    tail -30 "$out/$task.txt"
    exit $status
    ;;
  remux)
    # Real test streams through MDM's stream downloader and MP4 converter,
    # checked with Apple's media stack (what the iPhone uses) next to
    # FFmpeg's conversion of the same pieces, and decoded by FFmpeg too.
    flutter pub get > /dev/null
    brew install ffmpeg > "$out/brew.txt" 2>&1 || true
    status=0
    report="$out/remux.txt"
    while read -r name url quality <&3; do  # fd 3: ffmpeg reads stdin
      [ -z "$name" ] && continue
      echo "=== $name" >> "$report"
      if ! dart run tool/lab/hlsget.dart "$url" "/tmp/$name.mp4" "$quality" >> "$report" 2>&1; then
        echo "download or conversion failed" >> "$report"
        status=1
        continue
      fi
      parts=(/tmp/$name.mp4.part*)
      if [ -f "/tmp/$name.mp4" ]; then
        python3 tool/lab/mp4check.py "/tmp/$name.mp4" "${parts[0]}" 2>&1 | grep -E "^NAL|Error" >> "$report" || true
        if [ ${#parts[@]} -ge 2 ]; then
          ffmpeg -v error -y -i "${parts[0]}" -i "${parts[1]}" -map 0:v -map 1:a -c copy "/tmp/$name-ffmpeg.mp4" >> "$report" 2>&1 || true
        else
          ffmpeg -v error -y -i "${parts[0]}" -c copy "/tmp/$name-ffmpeg.mp4" >> "$report" 2>&1 || true
        fi
        for f in "/tmp/$name.mp4" "/tmp/$name-ffmpeg.mp4"; do
          [ -f "$f" ] || continue
          echo "--- $(basename "$f"): FFmpeg decode errors: $(ffmpeg -v error -i "$f" -f null - 2>&1 | wc -l | tr -d ' ')" >> "$report"
          ffprobe -v error -select_streams v:0 -show_entries packet=pts,dts,size,flags -of csv=p=0 "$f" 2>/dev/null | head -8 | tr '\n' ' ' >> "$report"
          echo >> "$report"
          swift tool/lab/avcheck.swift "$f" "$out/$(basename "$f" .mp4)" 2>/dev/null | grep -v "^picture" >> "$report" || status=1
        done
      else
        for f in /tmp/$name.mp4.part*.mp4; do
          swift tool/lab/avcheck.swift "$f" "$out/$(basename "$f" .mp4)" 2>/dev/null | grep -v "^picture" >> "$report" || status=1
        done
      fi
    done 3<<'LIST'
x36 https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8 low
bipbop https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/bipbop_4x3_variant.m3u8 high
advts https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_ts/master.m3u8 low
advfmp4 https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_fmp4/master.m3u8 low
LIST
    cat "$report"
    exit $status
    ;;
  *)
    echo "Unknown task: $task" >&2
    exit 2
    ;;
esac
