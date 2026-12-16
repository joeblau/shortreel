#!/bin/bash
# Build on a trusted Mac. Only the final, notarized ZIP and checksum leave this
# machine for GitHub. Apple's notary service receives the signed app first.
set -euo pipefail
cd "$(dirname "$0")/.."
version=${1:?Usage: release.sh MAJOR.MINOR.PATCH [build|notarize|collect|package|publish|all]}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'Expected a stable numeric release version.' >&2; exit 2; }
step=${2:-all}
repo=joeblau/shortreel
out=${SHORTREEL_OUTPUT:-"$PWD/build/release/$version"}
mkdir -p "$out"
out=$(cd "$out" && pwd)
archive="$out/ShortReel.xcarchive"
app="$archive/Products/Applications/ShortReel.app"
zip="$out/ShortReel-$version.zip"
team=${APPLE_TEAM_ID:-$(security find-identity -v -p codesigning | awk -F'[()]' '/"Developer ID Application:/{print $(NF-1)}' | sort -u)}
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo 'Set APPLE_TEAM_ID for a valid Developer ID Application identity.' >&2; exit 2; }

build() {
    local revision
    revision=$(git rev-parse HEAD)
    [[ -z "$(git status --porcelain -- .)" ]] || { echo 'Commit the Apple source changes first.' >&2; exit 1; }
    if [[ -e "$archive" || -e "$out/notarized" || -e "$zip" ]]; then
        echo 'Existing build found. Resume the next stage or select a fresh SHORTREEL_OUTPUT.' >&2
        exit 1
    fi
    Tests/run-release.sh
    xcodebuild -project ShortReel.xcodeproj -scheme ShortReel -configuration Release \
        -destination 'generic/platform=macOS' -archivePath "$archive" \
        -derivedDataPath "$out/DerivedData" -onlyUsePackageVersionsFromResolvedFile \
        ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Manual \
        CODE_SIGN_IDENTITY='Developer ID Application' DEVELOPMENT_TEAM="$team" \
        CODE_SIGN_ENTITLEMENTS=ShortReel.release.entitlements ENABLE_HARDENED_RUNTIME=YES \
        OTHER_CODE_SIGN_FLAGS=--timestamp MARKETING_VERSION="$version" \
        CURRENT_PROJECT_VERSION="${BUILD_NUMBER:-$(git rev-list --count HEAD)}" archive
    codesign --verify --deep --strict "$app"
    printf '%s\n' "$revision" > "$out/revision"
}

notarize() {
    if [[ -n "${NOTARY_PROFILE:-}" ]]; then
        ditto -c -k --keepParent "$app" "$out/submission.zip"
        xcrun notarytool submit "$out/submission.zip" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$app"
    else
        # Xcode can authenticate with the developer account in Settings → Accounts.
        local options="$out/ExportOptions.plist"
        plutil -create xml1 "$options"
        plutil -insert method -string developer-id "$options"
        plutil -insert destination -string upload "$options"
        plutil -insert signingStyle -string manual "$options"
        plutil -insert signingCertificate -string 'Developer ID Application' "$options"
        plutil -insert teamID -string "$team" "$options"
        xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$options" -allowProvisioningUpdates
        collect
    fi
}

collect() {
    local log="$out/notary-status.log"
    # Xcode finishes the upload before Apple's ticket is available.
    for (( attempt=1; attempt<=90; attempt++ )); do
        if xcodebuild -exportNotarizedApp -archivePath "$archive" -exportPath "$out/notarized" >"$log" 2>&1; then
            xcrun stapler validate "$out/notarized/ShortReel.app"
            return
        fi
        if ! grep -q 'processing and not ready for distribution' "$log"; then
            grep -E 'error:|EXPORT FAILED' "$log" >&2
            return 1
        fi
        echo "Waiting for Apple to notarize ShortReel (check $attempt of 90)"
        sleep 20
    done
    echo "Still processing. Run $0 $version collect to resume without submitting again." >&2
    return 1
}

package() {
    local signed="$app"
    if [[ -f "$out/notarized/ShortReel.app/Contents/Info.plist" ]]; then
        signed="$out/notarized/ShortReel.app"
    fi
    xcrun stapler validate "$signed"
    ditto -c -k --keepParent "$signed" "$zip"
    scripts/verify-release.sh "$zip" "$version" "$team"
    (cd "$out" && shasum -a 256 "ShortReel-$version.zip" > "ShortReel-$version.zip.sha256")
}

publish() {
    local revision
    revision=$(cat "$out/revision")
    [[ "$revision" == "$(git rev-parse HEAD)" && "$revision" == "$(gh api "repos/$repo/commits/main" --jq .sha)" ]] ||
        { echo 'The archive must match the commit on main.' >&2; exit 1; }
    scripts/verify-release.sh "$zip" "$version" "$team"
    (cd "$out" && [[ "$(shasum -a 256 "ShortReel-$version.zip")" == "$(cat "ShortReel-$version.zip.sha256")" ]])
    [[ "$(git remote get-url --push origin)" =~ ^(https://github.com/|git@github.com:)joeblau/shortreel(\.git)?$ ]]
    gh release create "v$version" "$zip" "$zip.sha256" --repo "$repo" --draft --target "$revision" \
        --title "ShortReel $version" --notes "View and control iPhones and Android devices on Apple silicon Macs running macOS 15 or later. See [setup and installation](https://github.com/$repo/blob/v$version/README.md)."
    git push origin "$revision:refs/tags/v$version"
}

case "$step" in
    all) build; notarize; package; publish ;;
    build|notarize|collect|package|publish) "$step" ;;
    *) echo "Unknown release step $step" >&2; exit 2 ;;
esac
