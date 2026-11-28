#!/bin/bash
# Downloads the pinned whisper.cpp framework and speech model used by the App Store build's mixed ES+EN mode.
# Both are verified by SHA-256 and kept out of git (AppStore/vendor/).
set -euo pipefail

vendor="$(cd "$(dirname "$0")" && pwd)/vendor"
framework_zip="whisper-b5454-xcframework.zip"
framework_sha=e57f8c48933000acabc13bb913fbe82805d483a2deff692cc6738836bd92393b
model="ggml-base-q5_1.bin"
model_sha=422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898
mkdir -p "$vendor"

matches() { printf '%s  %s\n' "$1" "$2" | shasum -a 256 -c --status; }

if [[ ! -d "$vendor/whisper.xcframework" ]]; then
    download="$vendor/$framework_zip"
    [[ -f "$download" ]] && matches "$framework_sha" "$download" || \
        curl -fL --retry 2 "https://github.com/ggml-org/whisper.cpp/releases/download/b5454/$framework_zip" -o "$download"
    matches "$framework_sha" "$download" || { echo "whisper.xcframework checksum mismatch" >&2; exit 1; }
    staging="$(mktemp -d)"
    trap 'rm -rf "$staging"' EXIT
    unzip -q "$download" -d "$staging"
    # Only the macOS slice is needed; keeping the xcframework layout lets Xcode embed and sign it.
    mkdir -p "$vendor/whisper.xcframework"
    cp -R "$staging/build-apple/whisper.xcframework/macos-arm64_x86_64" "$vendor/whisper.xcframework/"
    /usr/bin/python3 - "$staging/build-apple/whisper.xcframework/Info.plist" "$vendor/whisper.xcframework/Info.plist" <<'PY'
import plistlib, sys
info = plistlib.load(open(sys.argv[1], "rb"))
info["AvailableLibraries"] = [lib for lib in info["AvailableLibraries"] if lib["LibraryIdentifier"] == "macos-arm64_x86_64"]
plistlib.dump(info, open(sys.argv[2], "wb"))
PY
    rm -f "$download"
fi

if [[ ! -f "$vendor/$model" ]] || ! matches "$model_sha" "$vendor/$model"; then
    local_model="$HOME/Library/Application Support/Charlado/Models/$model"
    if [[ -f "$local_model" ]] && matches "$model_sha" "$local_model"; then
        cp "$local_model" "$vendor/$model"
    else
        curl -fL --retry 2 "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$model" -o "$vendor/$model"
    fi
    matches "$model_sha" "$vendor/$model" || { echo "model checksum mismatch" >&2; exit 1; }
fi
printf 'whisper listo en %s\n' "$vendor"
