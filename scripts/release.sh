#!/bin/bash
# Makes a Platform release other Macs can open without warnings: built for Apple silicon and Intel, signed with your
# Developer ID (hardened runtime, secure timestamp), notarized by Apple, the ticket stapled to the app, checked by
# Gatekeeper, and zipped with a SHA-256 beside it in .build/release/.
#
#   PLATFORM_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   PLATFORM_NOTARY_PROFILE=platform-notary \
#   bash scripts/release.sh
#
# One-time setup (needs an Apple Developer Program membership):
#   1. A "Developer ID Application" certificate in your login keychain: Xcode → Settings → Accounts → your team →
#      Manage Certificates → + → Developer ID Application. `security find-identity -v -p codesigning` lists it. (If
#      Xcode says only the Account Holder can, make it at developer.apple.com › Certificates from a signing request.)
#   2. Notary credentials kept in your keychain. Put your own Apple ID and team ID in, without brackets; it then asks
#      only for an app-specific password from account.apple.com, and nothing is written to this repository:
#        xcrun notarytool store-credentials platform-notary --apple-id you@example.com --team-id ABCDE12345
#
# bash scripts/release.sh --check builds and signs ad hoc and runs every check that doesn't need Apple (signature,
# hardened runtime, entitlements, both architectures, version), so the pipeline can be tried before the membership.
# A release is made from a clean, committed tree; --allow-dirty skips that check (never for a real release).
#
# --publish also puts the notarized zip and its SHA-256 on a DRAFT GitHub release (tag v<version>, notes from that
# version's section of CHANGELOG.md, or generated from the commits when it has none) with the gh CLI. A draft is visible only to the repository's collaborators: look it over on
# GitHub and press Publish there. The commit must already be pushed, and each version is released once (raise
# MARKETING_VERSION in project.yml for the next one).
set -euo pipefail
cd "$(dirname "$0")/.."

check=0
allow_dirty=0
publish=0
for arg in "$@"; do
  case "$arg" in
    --check) check=1 ;;
    --allow-dirty) allow_dirty=1 ;;
    --publish) publish=1 ;;
    *) echo "usage: scripts/release.sh [--check] [--allow-dirty] [--publish]" >&2; exit 2 ;;
  esac
done
[ "$publish" = 1 ] && [ "$check" = 1 ] && { echo "release: --publish needs a notarized build, not --check." >&2; exit 2; }
[ "$publish" = 1 ] && [ "$allow_dirty" = 1 ] && { echo "release: --publish releases only a clean, committed tree." >&2; exit 2; }

fail() { echo "release: $*" >&2; exit 1; }
step() { echo "==> $*"; }

identity="${PLATFORM_SIGN_IDENTITY:-}"
profile="${PLATFORM_NOTARY_PROFILE:-}"
if [ "$check" = 0 ]; then
  [ -n "$identity" ] || fail "set PLATFORM_SIGN_IDENTITY to your \"Developer ID Application: …\" identity (see the top of this script), or run with --check."
  [ -n "$profile" ] || fail "set PLATFORM_NOTARY_PROFILE to the notarytool keychain profile (see the top of this script)."
  case "$identity" in "Developer ID Application:"*) ;; *) fail "PLATFORM_SIGN_IDENTITY must be a Developer ID Application identity, not \"$identity\"." ;; esac
  security find-identity -v -p codesigning | grep -qF "\"$identity\"" \
    || fail "\"$identity\" isn't in your keychain (security find-identity -v -p codesigning lists what is)."
else
  identity="-"
fi

if [ "$allow_dirty" = 0 ] && [ -n "$(git status --porcelain)" ]; then
  fail "the working tree has uncommitted changes; commit them first so the release matches a commit."
fi
commit=$(git rev-parse --short HEAD)
if [ "$publish" = 1 ]; then
  command -v gh >/dev/null || fail "--publish needs the GitHub CLI (gh), signed in."
  git fetch --quiet origin
  [ -n "$(git branch -r --contains HEAD)" ] || fail "push $commit to GitHub first, so the release points at a commit people can see."
  marketing=$(sed -n 's/^ *MARKETING_VERSION: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' project.yml | head -n 1)
  [ -n "$marketing" ] && gh release view "v$marketing" >/dev/null 2>&1 \
    && fail "v$marketing is already released; raise MARKETING_VERSION in project.yml first."
fi

command -v xcodegen >/dev/null && xcodegen generate --quiet

step "Building Release for arm64 and x86_64 at $commit"
derived=.build/release-build
log=$(mktemp "${TMPDIR:-/tmp}/platform-release.XXXXXX")
if ! xcodebuild -project Platform.xcodeproj -scheme Platform -configuration Release -derivedDataPath "$derived" \
     -destination "generic/platform=macOS" ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build >"$log" 2>&1; then
  grep -E "error:" "$log" | head -n 20 || tail -n 20 "$log"
  fail "the build failed (full log: $log)."
fi
rm -f "$log"
built="$derived/Build/Products/Release/Platform.app"
[ -d "$built" ] || fail "the build didn't make Platform.app."

out=.build/release
mkdir -p "$out"
app="$out/Platform.app"
rm -rf "$app"
ditto "$built" "$app"
plist="$app/Contents/Info.plist"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")
[ "$bundle" = dev.platform.mac ] || fail "the built app's bundle identifier is $bundle, not dev.platform.mac."

step "Signing $version ($build) as ${identity/#-/ad hoc}"
# Hardened runtime and a secure timestamp are what notarization requires; the entitlements are the app's own (the
# microphone, for dictation) and never get-task-allow.
sign_flags=(--force --options runtime --entitlements Platform/Platform.entitlements --sign "$identity")
[ "$identity" != "-" ] && sign_flags+=(--timestamp)
# Nested code first, with the same identity and no entitlements: notarization rejects an app holding ad hoc code (the
# Dock tile plug-in).
nested_flags=(--force --options runtime --sign "$identity")
[ "$identity" != "-" ] && nested_flags+=(--timestamp)
for nested in "$app"/Contents/PlugIns/*; do
  [ -e "$nested" ] && codesign "${nested_flags[@]}" "$nested"
done
codesign "${sign_flags[@]}" "$app"

step "Checking the signature"
codesign --verify --deep --strict --verbose=2 "$app" 2>&1 | tail -n 2
details=$(codesign -dvv "$app" 2>&1)
grep -q "flags=.*runtime" <<<"$details" || fail "the hardened runtime is off."
entitlements=$(codesign -d --entitlements - --xml "$app" 2>/dev/null || true)
grep -q "get-task-allow" <<<"$entitlements" && fail "the app carries get-task-allow, which notarization rejects."
grep -q "com.apple.security.device.audio-input" <<<"$entitlements" || fail "the microphone entitlement is missing (dictation needs it)."
archs=$(lipo -archs "$app/Contents/MacOS/Platform")
for arch in arm64 x86_64; do grep -qw "$arch" <<<"$archs" || fail "the app isn't built for $arch (it has: $archs)."; done
echo "    hardened runtime, entitlements and architectures ($archs) are as they should be"

zip="$out/Platform-$version-$build.zip"
rm -f "$zip"
if [ "$check" = 1 ]; then
  ditto -c -k --keepParent "$app" "$zip"
  shasum -a 256 "$zip" | tee "$zip.sha256" >/dev/null
  step "Check passed. Signed ad hoc, so it isn't notarized: $zip"
  echo "    With a Developer ID, run without --check to sign, notarize and staple."
  exit 0
fi

step "Notarizing (this usually takes a few minutes)"
submit="$out/notarize-upload.zip"
ditto -c -k --keepParent "$app" "$submit"
result=$(xcrun notarytool submit "$submit" --keychain-profile "$profile" --wait --output-format json) || true
rm -f "$submit"
status=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("status",""))' "$result" 2>/dev/null || true)
id=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("id",""))' "$result" 2>/dev/null || true)
if [ "$status" != "Accepted" ]; then
  [ -n "$id" ] && xcrun notarytool log "$id" --keychain-profile "$profile" "$out/notary-log.json" >/dev/null 2>&1 || true
  detail=""
  [ -n "$id" ] && detail=" (submission $id; the notary log is in $out/notary-log.json)"
  fail "notarization ended as \"${status:-unknown}\"$detail."
fi

step "Stapling the ticket"
xcrun stapler staple "$app"
xcrun stapler validate "$app"

step "Asking Gatekeeper"
spctl --assess --type execute --verbose=2 "$app" 2>&1 | tee /dev/stderr | grep -q "source=Notarized Developer ID" \
  || fail "Gatekeeper doesn't accept the app as notarized."

ditto -c -k --keepParent "$app" "$zip"
shasum -a 256 "$zip" | tee "$zip.sha256" >/dev/null
step "Released Platform $version ($build) from $commit: $zip"
echo "    SHA-256: $(cut -d' ' -f1 "$zip.sha256")"

if [ "$publish" = 1 ]; then
  step "Making a draft GitHub release v$version"
  # The notes are this version's section of CHANGELOG.md ("## 0.2.0 (date)" up to the next "## "), if it has one.
  notes=(--generate-notes)
  if [ -f CHANGELOG.md ]; then
    # GitHub shows every line break in release notes, so wrapped lines are joined back into one per paragraph or item.
    awk -v v="$version" '$1 == "##" { if (on) exit; on = ($2 == v); next } on' CHANGELOG.md \
      | perl -0pe 's/(\S)[ \t]*\n(?![ \t]*\n|#|- )[ \t]*/$1 /g' >"$out/release-notes.md"
    if grep -q '[^[:space:]]' "$out/release-notes.md"; then
      notes=(--notes-file "$out/release-notes.md")
    else
      echo "    CHANGELOG.md has no section for $version, so GitHub writes the notes from the commits"
    fi
  fi
  url=$(gh release create "v$version" "$zip" "$zip.sha256" --draft --target "$(git rev-parse HEAD)" \
        --title "Platform $version" "${notes[@]}")
  echo "    $url"
  echo "    It's a draft: check it on GitHub, then press Publish release."
fi
