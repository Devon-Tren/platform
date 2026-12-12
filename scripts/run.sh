#!/bin/bash
# Builds the Mac app, puts it in Applications (so Spotlight, Launchpad and Finder find it) and opens it.
# Regenerates the Xcode project first when XcodeGen is installed.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null && xcodegen generate --quiet
xcodebuild -project Platform.xcodeproj -scheme Platform -configuration Release -derivedDataPath .build/xcode \
  -destination "platform=macOS,arch=$(uname -m)" build 2>&1 | grep -v "IDERunDestination" | tail -3
built=.build/xcode/Build/Products/Release/Platform.app
[ -d "$built" ] || { echo "The build didn't make Platform.app." >&2; exit 1; }

# /Applications when it can be written without a password, otherwise ~/Applications.
folder=/Applications
[ -w "$folder" ] || { folder="$HOME/Applications"; mkdir -p "$folder"; }
app="$folder/Platform.app"
if [ -e "$app" ]; then
  existing="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true)"
  if [ "$existing" != dev.platform.mac ]; then
    echo "$app is a different app (${existing:-unknown}), so it stays as it is." >&2
    exit 1
  fi
fi

# The running copy is quit first: `open` would only bring it forward, and its files are about to be replaced.
# Quitting stops running agents, which can take a while; launching before it has exited can leave
# the new copy without a window.
if pgrep -qf "Platform.app/Contents/MacOS/Platform"; then
  osascript -e 'tell application id "dev.platform.mac" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 120); do pgrep -qf "Platform.app/Contents/MacOS/Platform" || break; sleep 0.25; done
  if pgrep -qf "Platform.app/Contents/MacOS/Platform"; then
    echo "Platform is still quitting. Run this again once it has closed." >&2
    exit 1
  fi
fi

# Copied beside the old one, then swapped in, so a failed copy never leaves Applications without Platform.
staged="$folder/.Platform-installing.app"
rm -rf "$staged"
ditto "$built" "$staged"
rm -rf "$app"
mv "$staged" "$app"
# Notifications, Open With and the Dock go to the installed copy, not the one in the build folder.
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [ -x "$lsregister" ]; then
  "$lsregister" -u "$PWD/$built" >/dev/null 2>&1 || true
  "$lsregister" -f "$app" >/dev/null 2>&1 || true
fi
open "$app"
echo "Platform is installed in $folder."
