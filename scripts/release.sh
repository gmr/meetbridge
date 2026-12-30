#!/bin/bash
# Build, sign, notarize and publish a MeetBridge release to the gmr fork.
# Usage: scripts/release.sh [--dry-run]   (--dry-run: build and sign only)
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM=6ZWB9X826X
export CSC_NAME="Gavin Roy ($TEAM)"
REPO=gmr/meetbridge
PROFILE="${NOTARY_PROFILE:-meetbridge}"
VERSION=$(node -p "require('./package.json').version")
TAG="v$VERSION"
APP=dist/mac-arm64/MeetBridge.app
DMG="dist/MeetBridge-$VERSION-arm64.dmg"
ZIP="dist/MeetBridge-$VERSION-arm64.zip"
DRY_RUN=false

case "${1:-}" in
  '') ;;
  --dry-run) DRY_RUN=true ;;
  *) echo "Usage: $0 [--dry-run]" >&2; exit 2 ;;
esac

fail() { echo "release: $*" >&2; exit 1; }

# Do all checks before the slow build.
if ! $DRY_RUN; then
  [ -z "$(git status --porcelain)" ] || fail 'commit or stash your changes first'
  [ "$(git rev-parse HEAD)" = "$(git rev-parse '@{upstream}')" ] || fail 'push this branch first'
  ! git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || fail "$TAG exists; bump the version in package.json"
  remote_tag=$(git ls-remote --tags origin "refs/tags/$TAG")
  [ -z "$remote_tag" ] || fail "$TAG exists on origin; bump the version in package.json"
  gh auth status >/dev/null || fail 'run: gh auth login'
  xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null ||
    fail "run: xcrun notarytool store-credentials $PROFILE --apple-id <your-apple-id> --team-id $TEAM"
  export APPLE_KEYCHAIN_PROFILE="$PROFILE"
else
  unset APPLE_KEYCHAIN_PROFILE APPLE_API_KEY APPLE_ID
fi

rm -rf dist build/safari-extension
npm ci
npm test

# The extension needs its own Developer ID signature and sandbox, or notarization and Safari reject it.
xcodebuild -project MeetBridge.xcodeproj -scheme MeetBridgeExtension -configuration Release \
  -derivedDataPath build/safari-extension ARCHS=arm64 \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY='Developer ID Application' DEVELOPMENT_TEAM="$TEAM" \
  CODE_SIGN_ENTITLEMENTS=SafariExtension/Extension.entitlements CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
  ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS=--timestamp build
# The fuse step's ad-hoc re-sign would replace the extension signature. The real signing follows it anyway.
npx electron-builder --mac dmg --arm64 --publish never -c.electronFuses.resetAdHocDarwinSignature=false

codesign --verify --deep --strict "$APP"
codesign -dv "$APP/Contents/PlugIns/MeetBridgeExtension.appex" 2>&1 | grep "TeamIdentifier=$TEAM" >/dev/null ||
  fail 'the Safari extension lost its Developer ID signature'
codesign --force --timestamp --sign "Developer ID Application: $CSC_NAME" "$DMG"

if $DRY_RUN; then
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  echo "Dry run: signed, not notarized: $DMG $ZIP"
  exit 0
fi

xcrun stapler validate "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"
spctl --assess --type execute "$APP"

gh release create "$TAG" "$DMG" "$ZIP" --repo "$REPO" --target "$(git rev-parse HEAD)" \
  --title "MeetBridge $VERSION" --generate-notes
