#!/bin/bash
# Builds the sandboxed Mac App Store version of Charlado (APPSTORE flag: no mixed mode).
#   ./build-appstore.sh            archive + export a signed .pkg
#   ./build-appstore.sh --upload   also validate and upload it to App Store Connect
# Needs ~/.appstoreconnect/config.env (ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH).
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
store="$source_dir/AppStore"
build="$store/build"
source "$HOME/.appstoreconnect/config.env"
auth=(-allowProvisioningUpdates -authenticationKeyPath "$ASC_KEY_PATH"
      -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")

rm -rf "$build"
"$store/fetch-whisper.sh"
"$store/fetch-sherpa.sh"
mkdir -p "$build/Charlado.iconset" "$build/Assets.xcassets/AppIcon.appiconset"

# Self-check and icon generation use a plain host build.
MACOSX_DEPLOYMENT_TARGET=26.0 swiftc -swift-version 5 -O -D APPSTORE "$source_dir"/{main,Appearance,Features,MeetingMCP,CallAudio,MeetingDraft,StoreScreenshots,SpeakerDiarizer,MeetingExport}.swift \
    -o "$build/charlado-host"
"$build/charlado-host" --check
"$build/charlado-host" --iconset "$build/Charlado.iconset"

icons="$build/Assets.xcassets/AppIcon.appiconset"
cp "$build"/Charlado.iconset/*.png "$icons/"
python3 - "$icons" <<'PY'
import json, sys
images = [{"idiom": "mac", "size": f"{p}x{p}", "scale": f"{s}x",
           "filename": f"icon_{p}x{p}{'@2x' if s == 2 else ''}.png"}
          for p in (16, 32, 128, 256, 512) for s in (1, 2)]
json.dump({"images": images, "info": {"version": 1, "author": "xcode"}},
          open(f"{sys.argv[1]}/Contents.json", "w"), indent=2)
PY
printf '{"info":{"version":1,"author":"xcode"}}\n' > "$build/Assets.xcassets/Contents.json"

(cd "$store" && xcodegen generate --quiet)
xcodebuild archive -project "$store/Charlado.xcodeproj" -scheme Charlado -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$build/Charlado.xcarchive" "${auth[@]}" -quiet

cat > "$build/ExportOptions.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>export</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Apple Distribution</string>
  <key>installerSigningCertificate</key><string>3rd Party Mac Developer Installer</string>
  <key>provisioningProfiles</key><dict>
    <key>com.asymmetricfrequency.charlado</key><string>Charlado Mac App Store</string>
  </dict>
  <key>teamID</key><string>284343FDRW</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$build/Charlado.xcarchive" -exportPath "$build/export" \
    -exportOptionsPlist "$build/ExportOptions.plist" -quiet

package="$build/export/Charlado.pkg"
codesign -d --entitlements - "$build/Charlado.xcarchive/Products/Applications/Charlado.app" 2>/dev/null | grep -q app-sandbox
printf 'Paquete listo: %s\n' "$package"

if [[ "${1:-}" == "--upload" ]]; then
    xcrun altool --validate-app -f "$package" -t macos --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
    xcrun altool --upload-app -f "$package" -t macos --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
fi
