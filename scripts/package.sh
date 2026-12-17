#!/bin/zsh
# Copyright (C) 2026 Eloy Rastrero
# SPDX-License-Identifier: GPL-3.0-only
#
# Builds a release of the app from a clean clone of a commit and packs it in a disk image.
#
# Usage: scripts/package.sh [commit or tag]     (default: HEAD)
#
# The app is signed locally (ad hoc), with Hardened Runtime and without any entitlement.
# It carries no team, no certificate, no debugging symbols and no path of the machine that builds it.
set -euo pipefail

repository=${0:A:h:h}
reference=${1:-HEAD}
commit=$(git -C "$repository" rev-parse --verify "$reference^{commit}")

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

echo "Cloning $commit"
git clone --quiet --no-hardlinks "$repository" "$work/source"
git -C "$work/source" checkout --quiet --detach "$commit"

echo "Building"
xcodebuild \
    -project "$work/source/App/SFTPClient.xcodeproj" \
    -scheme SFTPClient \
    -configuration Release \
    -derivedDataPath "$work/build" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    DEBUG_INFORMATION_FORMAT=dwarf-with-dsym \
    DEPLOYMENT_POSTPROCESSING=YES STRIP_INSTALLED_PRODUCT=YES COPY_PHASE_STRIP=YES STRIP_STYLE=non-global \
    build > "$work/build.log" 2>&1 || { tail -40 "$work/build.log"; exit 1; }

apps=("$work"/build/Build/Products/Release/*.app(N))
(( ${#apps} == 1 )) || { echo "Expected one app, found ${#apps}"; exit 1; }
app=$apps[1]
helper="$app/Contents/MacOS/sftp-askpass"
[[ -x $helper ]] || { echo "The helper is not in the app"; exit 1; }

identifier() {
    codesign --display --verbose=2 "$1" 2>&1 | sed -n 's/^Identifier=//p'
}

echo "Signing"
# The helper first: the signature of the app covers it.
codesign --force --sign - --options runtime --timestamp=none --identifier "$(identifier "$helper")" "$helper"
codesign --force --sign - --options runtime --timestamp=none --identifier "$(identifier "$app")" "$app"

echo "Checking"
fail() { echo "Check failed: $1"; exit 1; }
codesign --verify --strict --deep "$app" || fail "the signature does not verify"
for code in "$app" "$helper"; do
    details=$(codesign --display --verbose=4 "$code" 2>&1)
    [[ $details == *"Signature=adhoc"* ]] || fail "$code:t is not signed locally"
    [[ $details == *"TeamIdentifier=not set"* ]] || fail "$code:t has a team"
    print -r -- "$details" | grep -q '^CodeDirectory.*flags=.*runtime' || fail "$code:t has no Hardened Runtime"
    entitlements=$(codesign --display --entitlements - --xml "$code" 2>/dev/null) || fail "the entitlements of $code:t cannot be read"
    [[ -z $entitlements ]] || fail "$code:t has entitlements"
done
for binary in "$app"/Contents/MacOS/*; do
    [[ $(lipo -archs "$binary") == arm64 ]] || fail "$binary:t is not arm64 only"
    if grep -a -q -F -e "$HOME" -e "$repository" -e "$work" -e "$work:A" -e /var/folders/ -e /Users/ "$binary"; then
        fail "$binary:t holds a path of this machine"
    fi
done

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
output="$repository/dist"
image="$output/closca-sftp-$version.dmg"
mkdir -p "$output"
rm -f "$image"

echo "Packing"
mkdir "$work/image"
ditto "$app" "$work/image/$app:t"
ln -s /Applications "$work/image/Applications"
# The license of the commit that was built, with an extension so that a double click opens it.
[[ -f "$work/source/LICENSE" ]] || fail "the license is not in the source"
cp "$work/source/LICENSE" "$work/image/LICENSE.txt"
hdiutil create -quiet -volname "Closca SFTP" -srcfolder "$work/image" -fs HFS+ -format UDZO "$image"

echo
echo "Image:    $image"
echo "Version:  $version"
echo "Commit:   $commit"
echo "SHA-256:  $(shasum -a 256 "$image" | cut -d' ' -f1)"
for code in "$app" "$helper"; do
    echo "CDHash of $code:t: $(codesign --display --verbose=4 "$code" 2>&1 | sed -n 's/^CDHash=//p')"
done
