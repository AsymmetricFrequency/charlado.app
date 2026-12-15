#!/bin/bash
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
app="$build_dir/Charlado.app"
destination="${1:-$HOME/Applications/Charlado.app}"

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks" "$build_dir/Charlado.iconset" "$(dirname "$destination")"
cp "$source_dir/Info.plist" "$app/Contents/Info.plist"
cp -R "$source_dir/Localization/"*.lproj "$app/Contents/Resources/"
cp "$source_dir/ThirdPartyNotices.txt" "$app/Contents/Resources/"

# Speaker recognition for meetings: sherpa-onnx and its models, pinned and verified (AppStore/fetch-sherpa.sh).
vendor="$source_dir/AppStore/vendor"
"$source_dir/AppStore/fetch-sherpa.sh" >/dev/null
frameworks=()
for name in sherpa_onnx onnxruntime; do
    slice="$vendor/$name.xcframework/macos-arm64_x86_64"
    cp -R "$slice/$name.framework" "$app/Contents/Frameworks/"
    frameworks+=(-F "$slice")
done
cp "$vendor/diarization/segmentation.onnx" "$vendor/diarization/speaker-embedding.onnx" "$app/Contents/Resources/"

MACOSX_DEPLOYMENT_TARGET=26.0 swiftc -swift-version 5 -O "$source_dir/main.swift" "$source_dir/Appearance.swift" "$source_dir/Features.swift" "$source_dir/MeetingMCP.swift" "$source_dir/CallAudio.swift" "$source_dir/MeetingDraft.swift" "$source_dir/StoreScreenshots.swift" "$source_dir/SpeakerDiarizer.swift" "$source_dir/MeetingExport.swift" \
    "${frameworks[@]}" -framework sherpa_onnx -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "$app/Contents/MacOS/Charlado"
"$app/Contents/MacOS/Charlado" --check
"$app/Contents/MacOS/Charlado" --iconset "$build_dir/Charlado.iconset"
iconutil -c icns "$build_dir/Charlado.iconset" -o "$app/Contents/Resources/Charlado.icns"
for framework in "$app/Contents/Frameworks/"*.framework; do
    codesign --force --sign "${CHARLADO_SIGN_IDENTITY:--}" "$framework"
done
codesign --force --sign "${CHARLADO_SIGN_IDENTITY:--}" "$app"
codesign --verify --strict "$app"
ditto "$app" "$destination"
printf '%s\n' "$destination"
