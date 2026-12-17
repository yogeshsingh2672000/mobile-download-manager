#!/usr/bin/env bash
# Signs a release APK with the MDM key from the repo's secrets. Every build carries
# the same signature, so a new APK installs over the old one and keeps its data.
# Usage: sign_apk.sh <input.apk> <output.apk>
set -euo pipefail

in="$1"
out="$2"
alias_name="mdm"
: "${ANDROID_KEYSTORE_BASE64:?the ANDROID_KEYSTORE_BASE64 secret is missing}"
: "${ANDROID_KEYSTORE_PASSWORD:?the ANDROID_KEYSTORE_PASSWORD secret is missing}"

build_tools="$(ls -d "$ANDROID_HOME"/build-tools/* | sort -V | tail -n 1)"
keystore="$RUNNER_TEMP/mdm-release.p12"
trap 'rm -f "$keystore"' EXIT
printf '%s' "$ANDROID_KEYSTORE_BASE64" | base64 -d > "$keystore"

# Fail with a clear message when the two secrets don't belong together.
if ! openssl pkcs12 -in "$keystore" -passin env:ANDROID_KEYSTORE_PASSWORD -nokeys -noout 2>/dev/null; then
  echo "::error::The ANDROID_KEYSTORE_PASSWORD secret does not open the key in ANDROID_KEYSTORE_BASE64."
  exit 1
fi

"$build_tools/apksigner" sign \
  --ks "$keystore" --ks-type PKCS12 --ks-key-alias "$alias_name" \
  --ks-pass env:ANDROID_KEYSTORE_PASSWORD --key-pass env:ANDROID_KEYSTORE_PASSWORD \
  --out "$out" "$in"
"$build_tools/apksigner" verify --print-certs "$out"
