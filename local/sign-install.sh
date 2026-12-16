#!/bin/bash
# Re-sign the unsigned device Studio.app for the user's free Personal Team and install it on their iPad or iPhone.
# User-approved changes vs. the release: bundle ID <your bundle ID>, no aps-environment (push).
# Usage: [DEVICE=ipad|iphone|<UDID>] sign-install.sh [profile.mobileprovision]   (default: iPad; newest Xcode-managed PolyformSlicer profile)
set -euo pipefail
# Private values live in local/devices.env (not committed): PADSLICE_IPAD_ID, PADSLICE_IPHONE_ID,
# PADSLICE_BUNDLE_ID and PADSLICE_SIGNING_IDENTITY (the certificate's SHA-1).
[ -f "$(dirname "$0")/devices.env" ] && . "$(dirname "$0")/devices.env"
SRC=/Volumes/crucial1tb/PolyformSlicer/build/native/app-device-Release/Build/Products/Release-iphoneos/Studio.app
OUT=/Volumes/crucial1tb/PolyformSlicer/build/signed
IDENTITY=${PADSLICE_SIGNING_IDENTITY:?set PADSLICE_SIGNING_IDENTITY}   # Apple Development certificate SHA-1
BUNDLE_ID=${PADSLICE_BUNDLE_ID:?set PADSLICE_BUNDLE_ID}
case "${DEVICE:-ipad}" in
  ipad)   DEVICE=${PADSLICE_IPAD_ID:?set PADSLICE_IPAD_ID} ;;   # iPad
  iphone) DEVICE=${PADSLICE_IPHONE_ID:?set PADSLICE_IPHONE_ID} ;;   # iPhone
esac
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Volumes/crucial1tb/APPS/Xcode.app/Contents/Developer}

PROFILE=${1:-}
if [ -z "$PROFILE" ]; then
  while IFS= read -r p; do
    if security cms -D -i "$p" 2>/dev/null | plutil -extract Name raw - 2>/dev/null | grep -q "$BUNDLE_ID"; then PROFILE=$p; break; fi
  done < <(ls -t ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles/*.mobileprovision)
fi
[ -n "$PROFILE" ] || { echo "No provisioning profile for $BUNDLE_ID"; exit 1; }
echo "-- profile: $PROFILE (expires $(security cms -D -i "$PROFILE" | plutil -extract ExpirationDate raw -))"

rm -rf "$OUT"; mkdir -p "$OUT"
ditto "$SRC" "$OUT/Studio.app"
APP="$OUT/Studio.app"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Info.plist"
rm -rf "$APP/_CodeSignature"
cp "$PROFILE" "$APP/embedded.mobileprovision"
security cms -D -i "$PROFILE" > "$OUT/profile.plist"
/usr/libexec/PlistBuddy -x -c "Print :Entitlements" "$OUT/profile.plist" > "$OUT/entitlements.plist"
codesign --force --sign "$IDENTITY" --entitlements "$OUT/entitlements.plist" --generate-entitlement-der "$APP"
codesign --verify --deep --strict "$APP"
security cms -D -i "$PROFILE" | plutil -extract ProvisionedDevices json -o - - | grep -q "$DEVICE" \
  || { echo "The profile doesn't include device $DEVICE"; exit 1; }
echo "-- installing"
xcrun devicectl device install app --device "$DEVICE" "$APP" | grep -E "installed|bundleID"
