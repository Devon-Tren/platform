#!/bin/bash
# Builds the `platform` command line and installs it in ~/.local/bin (or the folder given).
# Platform listens for it only while Settings › Remote › Command line is on.
set -euo pipefail
cd "$(dirname "$0")/.."
destination="${1:-$HOME/.local/bin}"
swift build --package-path Packages/PlatformEngine --product platform -c release >/dev/null
mkdir -p "$destination"
install -m 0755 "Packages/PlatformEngine/.build/release/platform" "$destination/platform"
echo "Installed $destination/platform"
case ":$PATH:" in
  *":$destination:"*) ;;
  *) echo "Add it to your PATH: export PATH=\"$destination:\$PATH\"" ;;
esac
