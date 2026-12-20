#!/usr/bin/env bash
# Packs MDM's Python part (python/: yt-dlp inside the iPhone app) for an
# iPhone build. Run on a Mac from the repo root, before flutter build ios.
#
# serious_python downloads Python for iOS, installs yt-dlp and its helpers
# with pip, and stages everything into its plugin (serious_python_darwin),
# which flutter build then embeds. Writes build/python/env.sh: source it
# before flutter build, so SwiftPM sees the staged files.
set -euo pipefail
root="$PWD"
out="$root/build/python"
rm -rf "$out"
mkdir -p "$out"

flutter pub get > /dev/null
# The app's own copy of serious_python_darwin (the one flutter build uses).
darwin="$(python3 - <<'PY'
import json, urllib.parse, urllib.request
for p in json.load(open('.dart_tool/package_config.json'))['packages']:
    if p['name'] == 'serious_python_darwin':
        root = p['rootUri']
        if root.startswith('file://'):
            root = urllib.request.url2pathname(urllib.parse.urlparse(root).path)
        print(root.rstrip('/') + '/darwin')
PY
)"
[ -d "$darwin" ] || { echo "serious_python_darwin not found" >&2; exit 1; }

export SERIOUS_PYTHON_DARWIN_DIR="$darwin"
export SERIOUS_PYTHON_SITE_PACKAGES="$out/site-packages"
export SERIOUS_PYTHON_APP="$out/app"
export SERIOUS_PYTHON_BUNDLE_ID=io.github.yogeshsingh2672000.mdm
export SERIOUS_PYTHON_SPM_KEY_FILE="$out/spm_key"

(
  cd tool/python_pack
  flutter pub get > /dev/null
  dart run serious_python:main package "$root/python" -p iOS \
    -r yt-dlp -r yt-dlp-ejs -r certifi --cleanup-packages
)

{
  echo "export SERIOUS_PYTHON_DARWIN_DIR='$darwin'"
  echo "export SERIOUS_PYTHON_SITE_PACKAGES='$SERIOUS_PYTHON_SITE_PACKAGES'"
  echo "export SERIOUS_PYTHON_APP='$SERIOUS_PYTHON_APP'"
  echo "export SERIOUS_PYTHON_BUNDLE_ID='$SERIOUS_PYTHON_BUNDLE_ID'"
  echo "export SP_NATIVE_SET='$(cat "$SERIOUS_PYTHON_SPM_KEY_FILE")'"
} > "$out/env.sh"
echo "Python packed:"
ls "$out/site-packages" | head -20
