#!/bin/bash
# Sign a copy of TinyStatus.app for Mac TestFlight and upload it.
# The GitHub DMG is left untouched: this script never codesigns TinyStatus.app
# in the repo root. Sandbox and the provisioning profile apply only to the copy.
set -euo pipefail

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$root"

required=(
  APPSTORE_API_KEY_ID
  APPSTORE_API_ISSUER_ID
  APPSTORE_API_KEY_P8
  APPSTORE_CERT_P12
  APPSTORE_CERT_PASSWORD
  APPSTORE_PROFILE
)
missing=()
for name in "${required[@]}"; do
  if [[ -z "${!name:-}" ]]; then
    missing+=("$name")
  fi
done
if ((${#missing[@]})); then
  echo "TestFlight upload blocked. Missing secrets: ${missing[*]}" >&2
  echo "The GitHub DMG job does not need these. Apple was not contacted." >&2
  exit 1
fi

src_app="$root/TinyStatus.app"
if [[ ! -d "$src_app" ]]; then
  echo "Missing $src_app. Run make universal first." >&2
  exit 1
fi

decode() {
  # macOS base64 has no --decode. openssl accepts standard and URL-safe padding.
  printf '%s' "$1" | openssl base64 -d -A > "$2"
}

work="${RUNNER_TEMP:-$(mktemp -d)}"
mkdir -p "$work"
app="$work/TinyStatus.app"
rm -rf "$app"
cp -R "$src_app" "$app"

decode "$APPSTORE_CERT_P12" "$work/cert.p12"
decode "$APPSTORE_PROFILE" "$work/app.provisionprofile"
decode "$APPSTORE_API_KEY_P8" "$work/AuthKey.p8"

# Reject a decoded payload that is still empty or clearly not a key.
if [[ ! -s "$work/cert.p12" || ! -s "$work/app.provisionprofile" || ! -s "$work/AuthKey.p8" ]]; then
  echo "A TestFlight secret decoded to an empty file." >&2
  exit 1
fi

security cms -D -i "$work/app.provisionprofile" > "$work/profile.plist"
app_id=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$work/profile.plist")
team_id=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.team-identifier' "$work/profile.plist")
case "$app_id" in
  "$team_id.net.duyet.tiny-status") ;;
  *)
    echo "Provisioning profile application-identifier is $app_id, want $team_id.net.duyet.tiny-status" >&2
    exit 1
    ;;
esac
# App Sandbox is an unrestricted macOS entitlement. A Mac App Store profile
# authorises the bundle id; it does not have to list app-sandbox. The signed
# copy still claims that entitlement below.

plist="$app/Contents/Info.plist"
marketing=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
/usr/libexec/PlistBuddy -c 'Delete :ITSAppUsesNonExemptEncryption' "$plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Add :ITSAppUsesNonExemptEncryption bool false' "$plist"

sdk=$(xcrun --show-sdk-path)
arch=$(uname -m)
sdkver=$(xcrun --show-sdk-version | cut -d. -f1)
mkdir -p "$root/.build"
swiftc -parse-as-library \
  "$root/Sources/TinyStatus/TestFlightBuild.swift" \
  "$root/scripts/print-testflight-build.swift" \
  -o "$root/.build/print-testflight-build" \
  -sdk "$sdk" -target "${arch}-apple-macos${sdkver}"
build=$(
  MARKETING_VERSION="$marketing" \
  HIGHEST_ACCEPTED="${HIGHEST_ACCEPTED:-0}" \
  NOW="${NOW:-$(date +%s)}" \
  "$root/.build/print-testflight-build"
)
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$plist"
echo "TestFlight marketing=$marketing build=$build bundle=net.duyet.tiny-status"

cp "$work/app.provisionprofile" "$app/Contents/embedded.provisionprofile"

# Sign with the repo entitlements (sandbox + network + config path). If the
# profile does not allow the temporary exception, sign again with the profile
# entitlements so the upload still reaches Apple. The profile must stay sandboxed.
/usr/libexec/PlistBuddy -x -c 'Print :Entitlements' "$work/profile.plist" > "$work/profile.entitlements"

kc="$work/build.keychain"
security create-keychain -p ci "$kc"
security set-keychain-settings -lut 3600 "$kc"
security unlock-keychain -p ci "$kc"
security import "$work/cert.p12" -k "$kc" -P "$APPSTORE_CERT_PASSWORD" -T /usr/bin/codesign -T /usr/bin/productbuild -T /usr/bin/security
security set-key-partition-list -S apple-tool:,apple:,codesign:,productbuild: -s -k ci "$kc"
security list-keychains -d user -s "$kc"

app_sign=$(security find-identity -v -p codesigning "$kc" | awk -F'"' '/Apple Distribution|3rd Party Mac Developer Application/{print $2; exit}' || true)
pkg_sign=$(security find-identity -v "$kc" | awk -F'"' '/Mac Installer Distribution|3rd Party Mac Developer Installer/{print $2; exit}' || true)
if [[ -z "$app_sign" || -z "$pkg_sign" ]]; then
  echo "P12 is missing an Apple Distribution identity or a Mac Installer Distribution identity." >&2
  security find-identity -v "$kc" | awk -F'"' '{print $2}' >&2
  exit 1
fi
echo "App identity: $app_sign"
echo "Pkg identity: $pkg_sign"

sign_with() {
  codesign --force --options runtime --timestamp --generate-entitlement-der \
    --entitlements "$1" \
    --sign "$app_sign" \
    "$app"
}

# TestFlight requires the profile's application identifier in the signature
# (ITMS-90886). The home-relative exception is restricted; drop only that key
# if codesign rejects it, and keep sandbox plus the identifier.
cp "$root/entitlements/TestFlight.entitlements" "$work/sign.entitlements"
/usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $app_id" "$work/sign.entitlements"
/usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $team_id" "$work/sign.entitlements"
cp "$work/sign.entitlements" "$work/sandbox-only.entitlements"
/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.temporary-exception.files.home-relative-path.read-write' "$work/sandbox-only.entitlements"
set +e
sign_with "$work/sign.entitlements"
sign_rc=$?
set -e
if [[ "$sign_rc" -ne 0 ]]; then
  echo "Repo entitlements were rejected (exit $sign_rc). Signing without the home-relative exception." >&2
  sign_with "$work/sandbox-only.entitlements"
fi
codesign --verify --strict --verbose=2 "$app"
ents=$(codesign -d --entitlements :- "$app" 2>/dev/null || true)
printf '%s\n' "$ents" | grep -A1 'com.apple.security.app-sandbox' | grep -q '<true/>'

pkg="$work/TinyStatus-${marketing}-${build}.pkg"
productbuild --component "$app" /Applications --sign "$pkg_sign" "$pkg"

key_dir="$HOME/.appstoreconnect/private_keys"
mkdir -p "$key_dir" "$work/private_keys"
cp "$work/AuthKey.p8" "$key_dir/AuthKey_${APPSTORE_API_KEY_ID}.p8"
cp "$work/AuthKey.p8" "$work/private_keys/AuthKey_${APPSTORE_API_KEY_ID}.p8"

echo "Uploading $pkg to App Store Connect"
upload_log="$work/upload.log"
set +e
if xcrun --find altool >/dev/null 2>&1; then
  xcrun altool --upload-app --type osx --file "$pkg" \
    --apiKey "$APPSTORE_API_KEY_ID" \
    --apiIssuer "$APPSTORE_API_ISSUER_ID" \
    --show-progress 2>&1 | tee "$upload_log"
  upload_rc=${PIPESTATUS[0]}
else
  xcrun iTMSTransporter -m upload -assetFile "$pkg" \
    -apiKey "$APPSTORE_API_KEY_ID" \
    -apiIssuer "$APPSTORE_API_ISSUER_ID" \
    -v informational 2>&1 | tee "$upload_log"
  upload_rc=${PIPESTATUS[0]}
fi
set -e
if [[ "$upload_rc" -ne 0 ]]; then
  echo "Apple rejected the TestFlight upload (exit $upload_rc)." >&2
  exit "$upload_rc"
fi
if ! grep -E -q 'No errors uploading|UPLOAD SUCCEEDED|uploaded successfully' "$upload_log"; then
  echo "Upload tool exited 0 but the log has no Apple acceptance line." >&2
  exit 1
fi
echo "Apple accepted the TestFlight upload (marketing $marketing, build $build)."
