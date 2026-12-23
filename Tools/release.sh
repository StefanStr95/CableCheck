#!/bin/zsh
# Builds a Developer-ID-signed, notarized and stapled CableCheck.app plus DMG in dist/.
#
#   Tools/release.sh            build, sign, notarize, staple
#   Tools/release.sh --no-notarize   build and sign only (for a quick check)
#
# Needs the "Developer ID Application" certificate in the keychain and the notarytool
# profile "CableCheck" (xcrun notarytool store-credentials CableCheck ...).
set -euo pipefail

PROFILE="CableCheck"
TEAM_ID="2T285248D3"
ROOT="${0:A:h:h}"
DIST="$ROOT/dist"
DERIVED="$ROOT/build-release"
NOTARIZE=1
[[ "${1:-}" == "--no-notarize" ]] && NOTARIZE=0

cd "$ROOT"
rm -rf "$DIST"
mkdir -p "$DIST"

echo "==> Archive (Release, arm64 + x86_64)"
xcodebuild archive \
  -project CableCheck.xcodeproj \
  -scheme CableCheck \
  -configuration Release \
  -destination "generic/platform=macOS" \
  -derivedDataPath "$DERIVED" \
  -archivePath "$DIST/CableCheck.xcarchive" \
  -quiet

echo "==> Export (Developer ID)"
cat > "$DIST/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key><string>developer-id</string>
	<key>teamID</key><string>$TEAM_ID</string>
	<key>signingStyle</key><string>manual</string>
	<key>signingCertificate</key><string>Developer ID Application</string>
</dict>
</plist>
EOF
xcodebuild -exportArchive \
  -archivePath "$DIST/CableCheck.xcarchive" \
  -exportPath "$DIST" \
  -exportOptionsPlist "$DIST/ExportOptions.plist" \
  -quiet

APP="$DIST/CableCheck.app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$APP/Contents/Info.plist")
DMG="$DIST/CableCheck-$VERSION.dmg"

# Kept outside dist/, which every run empties: the dSYMs are needed to read crash reports.
ARCHIVE="$ROOT/archives/CableCheck-$VERSION-$BUILD.xcarchive"
mkdir -p "$ROOT/archives"
rm -rf "$ARCHIVE"
mv "$DIST/CableCheck.xcarchive" "$ARCHIVE"

echo "==> Verify signature"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -dvv "$APP" 2>&1 | grep -E "Authority=Developer ID|TeamIdentifier|flags|Timestamp"
lipo -archs "$APP/Contents/MacOS/CableCheck"

notarize() {
  echo "==> Notarize $(basename "$1")"
  xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait --output-format plist > "$DIST/notary.plist" || true
  local notary_status=$(/usr/libexec/PlistBuddy -c "Print status" "$DIST/notary.plist" 2>/dev/null || echo "unknown")
  local id=$(/usr/libexec/PlistBuddy -c "Print id" "$DIST/notary.plist" 2>/dev/null || echo "")
  echo "    status: $notary_status ($id)"
  if [[ "$notary_status" != "Accepted" ]]; then
    [[ -n "$id" ]] && xcrun notarytool log "$id" --keychain-profile "$PROFILE"
    exit 1
  fi
}

if (( NOTARIZE )); then
  ditto -c -k --keepParent "$APP" "$DIST/CableCheck-upload.zip"
  notarize "$DIST/CableCheck-upload.zip"
  rm "$DIST/CableCheck-upload.zip"
  xcrun stapler staple "$APP"
fi

echo "==> DMG"
STAGE="$DIST/dmg-stage"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/CableCheck.app"
ln -s /Applications "$STAGE/Applications"
swift "$ROOT/Tools/make-guide.swift" "$ROOT/Docs/Guide.html" "$STAGE/CableCheck Guide.pdf"
hdiutil create -volname "CableCheck" -srcfolder "$STAGE" -ov -format UDZO "$DMG" -quiet
rm -rf "$STAGE"
codesign --sign "Developer ID Application" --timestamp "$DMG"

if (( NOTARIZE )); then
  notarize "$DMG"
  xcrun stapler staple "$DMG"
  echo "==> Gatekeeper"
  spctl -a -vv -t exec "$APP"
  spctl -a -vv -t open --context context:primary-signature "$DMG"
fi

rm -f "$DIST/notary.plist" "$DIST/ExportOptions.plist" "$DIST/DistributionSummary.plist" "$DIST/Packaging.log"
echo "==> Done: $DMG"
