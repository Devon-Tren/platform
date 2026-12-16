#!/bin/bash
# Screenshots of Platform's main screens: scripts/screenshots.sh <folder>
# Platform's own agents and reviewers use it to see the interface (Settings → Commands → Screenshot command), and
# you can run it too. It builds the Debug app (reusing the build verification makes in .build/verify) and lets it
# draw each screen into a PNG itself (Platform/DebugSnapshots.swift): sample data and a throwaway data folder, no
# window on screen, no Dock icon, and it never takes focus. PLATFORM_SNAPSHOT_ONLY picks other screens.
set -euo pipefail
out=${1:?usage: scripts/screenshots.sh <folder>}
mkdir -p "$out"
out=$(cd "$out" && pwd)
cd "$(dirname "$0")/.."
root=$(pwd)
data=$(mktemp -d "${TMPDIR:-/tmp}/platform-screens.XXXXXX")
pid=""
cleanup() {
  if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
  rm -rf "$data"
}
trap cleanup EXIT
trap 'exit 143' TERM INT HUP
trap 'exit 142' ALRM

if ! xcodebuild -project Platform.xcodeproj -scheme Platform -configuration Debug -derivedDataPath .build/verify \
     CODE_SIGNING_ALLOWED=NO build >"$data/build.log" 2>&1; then
  echo "The Debug build failed:"
  grep -E "error:" "$data/build.log" | head -n 20 || tail -n 20 "$data/build.log"
  exit 1
fi

find "$out" -maxdepth 1 -name '*.png' -delete
PLATFORM_SUPPORT_DIR="$data/support" PLATFORM_SNAPSHOT_DIR="$out" PLATFORM_SNAPSHOT_QUIET=1 PLATFORM_SNAPSHOT_REPO="$root" \
PLATFORM_SNAPSHOT_ONLY="${PLATFORM_SNAPSHOT_ONLY:-1-chat,1c-plan,20-ide,3-project,5-tasks,7-settings,9-general}" \
  .build/verify/Build/Products/Debug/Platform.app/Contents/MacOS/Platform >"$data/app.log" 2>&1 &
pid=$!
for _ in $(seq 1 240); do
  kill -0 "$pid" 2>/dev/null || break
  sleep 0.5
done
if kill -0 "$pid" 2>/dev/null; then
  echo "Platform didn't finish its screenshots within 2 minutes."
  exit 1
fi
pid=""
shopt -s nullglob
pictures=("$out"/*.png)
if [ ${#pictures[@]} -eq 0 ]; then
  echo "Platform wrote no screenshots:"
  tail -n 20 "$data/app.log"
  exit 1
fi
printf '%s\n' "${pictures[@]}"
