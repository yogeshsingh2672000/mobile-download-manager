#!/usr/bin/env bash
# Generates the standard Android and iOS project files, which are not kept in the
# repo, then applies MDM's settings to them. `flutter create` never overwrites a
# file that already exists, so this is safe to run more than once.
set -euo pipefail

flutter create --project-name mdm --org io.github.yogeshsingh2672000 --platforms android,ios .

# Name shown under the app icon.
manifest=android/app/src/main/AndroidManifest.xml
if [ -f "$manifest" ]; then
  sed -i.bak 's/android:label="mdm"/android:label="MDM"/' "$manifest" && rm -f "$manifest.bak"
fi
plist=ios/Runner/Info.plist
if [ -f "$plist" ] && command -v plutil >/dev/null 2>&1; then
  plutil -replace CFBundleDisplayName -string MDM "$plist"
fi
