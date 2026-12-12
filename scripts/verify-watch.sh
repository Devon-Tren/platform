#!/bin/bash
# Build + test loop for Platform's Swift packages.
#
# Run once in Terminal and leave it open:   bash scripts/verify-watch.sh
#
# Each time .verify/request changes it runs `swift build` and `swift test` for every
# package under Packages/ and writes the full output to .verify/result.log.
# It runs only those fixed commands. The request file's content is an opaque label;
# a label starting with "clean-" also runs `swift package clean` first.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
V="$ROOT/.verify"
mkdir -p "$V"

run_once() {
  local label="$1" tmp="$V/result.tmp" overall=PASS found=0 pkg name warnings
  {
    echo "label: $label"
    echo "started: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "macos: $(sw_vers -productVersion 2>&1)"
    echo "swift: $(swift --version 2>&1 | head -1)"
    echo "developer-dir: $(xcode-select -p 2>&1)"
    for manifest in "$ROOT"/Packages/*/Package.swift; do
      [ -f "$manifest" ] || continue
      found=1
      pkg="$(dirname "$manifest")"
      name="$(basename "$pkg")"
      case "$label" in clean-*) (cd "$pkg" && swift package clean) ;; esac
      echo "=== $name: swift build ==="
      if (cd "$pkg" && swift build 2>&1); then
        echo "build[$name]: ok"
      else
        echo "build[$name]: FAILED"; overall=FAIL; continue
      fi
      echo "=== $name: swift test ==="
      if (cd "$pkg" && PLATFORM_REQUIRE_AGENT_CLIS=1 swift test 2>&1); then
        echo "test[$name]: ok"
      else
        echo "test[$name]: FAILED"; overall=FAIL
      fi
    done
    [ "$found" = 1 ] || { echo "no packages found under Packages/"; overall=FAIL; }
    echo "finished: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$tmp" 2>&1
  warnings="$(grep -c 'warning:' "$tmp")"
  echo "warnings: $warnings" >> "$tmp"
  echo "status: $overall" >> "$tmp"
  mv "$tmp" "$V/result.log"
  echo "[$(date +%H:%M:%S)] $label -> $overall ($warnings warnings)  .verify/result.log"
}

last="initial"
echo "Watching $V/request  (Ctrl-C to stop)"
run_once "clean-initial"
while true; do
  sleep 2
  [ -f "$V/request" ] || continue
  label="$(tr -cd 'A-Za-z0-9._-' < "$V/request" | cut -c1-64)"
  [ -n "$label" ] || continue
  if [ "$label" != "$last" ]; then
    last="$label"
    run_once "$label"
  fi
done
