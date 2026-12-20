#!/bin/bash
# Starts an iPhone test lab run (.github/workflows/ios-lab.yml) with the
# uncommitted changes as a patch on the pushed HEAD.
#   lab.sh <task>        prints the run id
set -euo pipefail
task="${1:-smoke}"
repo="$(git rev-parse --show-toplevel)"
work="${LAB_WORK:-$repo/build/lab}"
GH="${GH:-gh}"
mkdir -p "$work"
cd "$repo"
git fetch -q origin
base=$(git rev-parse HEAD)
git merge-base --is-ancestor "$base" origin/main || { echo "HEAD is not pushed" >&2; exit 1; }
idx="$work/index"
rm -f "$idx"
GIT_INDEX_FILE="$idx" git read-tree HEAD
GIT_INDEX_FILE="$idx" git add -A 2>/dev/null
GIT_INDEX_FILE="$idx" git diff --cached --binary "$base" > "$work/patch.diff"
rm -f "$idx"
python - "$work/patch.diff" "$work/inputs.json" "$base" "$task" <<'PY'
import base64, gzip, json, sys
raw = open(sys.argv[1], 'rb').read()
b64 = base64.b64encode(gzip.compress(raw, 9)).decode()
if len(b64) > 60000:
    sys.exit(f"patch too big for the lab: {len(b64)} characters")
json.dump({"base": sys.argv[3], "task": sys.argv[4], "patch": b64}, open(sys.argv[2], 'w'))
print(f"patch: {len(raw)} bytes, {len(b64)} characters", file=sys.stderr)
PY
before=$("$GH" run list --workflow ios-lab.yml --limit 1 --json databaseId -q '.[0].databaseId')
"$GH" workflow run ios-lab.yml --json < "$work/inputs.json" > /dev/null
for i in $(seq 1 20); do
  sleep 3
  id=$("$GH" run list --workflow ios-lab.yml --limit 1 --json databaseId -q '.[0].databaseId')
  if [ "$id" != "$before" ]; then echo "$id"; exit 0; fi
done
echo "run did not appear" >&2; exit 1
