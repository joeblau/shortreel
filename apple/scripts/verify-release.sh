#!/bin/bash
# Verify the actual ZIP, including the ticket inside the app, before publication.
set -euo pipefail
zip=${1:?Usage: verify-release.sh ZIP VERSION TEAM}
version=${2:?Missing release version}
team=${3:?Missing Developer ID team}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$team" =~ ^[A-Z0-9]{10}$ ]]
work=$(mktemp -d "${TMPDIR:-/tmp}/shortreel-verify.XXXXXX")
trap 'rm -rf "$work"' EXIT
ditto -x -k "$zip" "$work"
app="$work/ShortReel.app"
info="$app/Contents/Info.plist"
[[ "$(plutil -extract CFBundleShortVersionString raw "$info")" == "$version" ]]
[[ "$(plutil -extract LSMinimumSystemVersion raw "$info")" == 15.0 ]]
lipo -verify_arch arm64 "$app/Contents/MacOS/ShortReel"
codesign --verify --deep --strict --verbose=2 \
    -R="anchor apple generic and identifier \"com.joeblau.shortreel\" and certificate leaf[subject.OU] = \"$team\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" "$app"
codesign -dv "$app" 2>&1 | grep 'flags=.*runtime'
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=2 "$app"
shasum -a 256 "$zip"
