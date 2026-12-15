#!/bin/bash
# Downloads the pinned sherpa-onnx speaker-diarization runtime and models used to tell meeting speakers apart.
# Everything is verified by SHA-256 and kept out of git (AppStore/vendor/). Licenses: sherpa-onnx and the
# 3D-Speaker CAM++ model Apache-2.0, onnxruntime and pyannote segmentation-3.0 MIT (see ThirdPartyNotices.txt).
set -euo pipefail

vendor="$(cd "$(dirname "$0")" && pwd)/vendor"
release="https://github.com/k2-fsa/sherpa-onnx/releases/download"
libs="sherpa-onnx-v2.0.3-osx-universal2-shared-no-tts-lib"
libs_sha=749acfadb36f044c5bb4fb11903a7fde2f8468cb3c183a05bb881326982d3af7
header_url="https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v2.0.3/sherpa-onnx/c-api/c-api.h"
header_sha=1f738de63a206328253ff471edda96b011fa1bd6f2a028f82967a7761abc2edd
segmentation="sherpa-onnx-pyannote-segmentation-3-0"
segmentation_sha=24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488
segmentation_model_sha=220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079
embedding="3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"
embedding_sha=53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b
models="$vendor/diarization"
mkdir -p "$vendor" "$models"

matches() { printf '%s  %s\n' "$1" "$2" | shasum -a 256 -c --status; }
fetch() { # url sha destination
    [[ -f "$3" ]] && matches "$2" "$3" && return
    curl -fsSL --retry 2 "$1" -o "$3"
    matches "$2" "$3" || { echo "checksum mismatch: $1" >&2; rm -f "$3"; exit 1; }
}

staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT

# Wraps a dylib as a versioned macOS framework so Xcode can embed and sign it.
make_framework() { # name dylib [header]
    local name="$1" framework="$staging/frameworks/$1.framework"
    mkdir -p "$framework/Versions/A/Resources"
    cp "$2" "$framework/Versions/A/$name"
    install_name_tool -id "@rpath/$name.framework/Versions/A/$name" "$framework/Versions/A/$name" 2>/dev/null
    if [[ $# -ge 3 ]]; then
        mkdir -p "$framework/Versions/A/Headers" "$framework/Versions/A/Modules"
        cp "$3" "$framework/Versions/A/Headers/"
        printf 'framework module %s {\n    umbrella header "%s"\n    export *\n}\n' "$name" "$(basename "$3")" \
            > "$framework/Versions/A/Modules/module.modulemap"
        ln -s Versions/Current/Headers "$framework/Headers"
        ln -s Versions/Current/Modules "$framework/Modules"
    fi
    /usr/bin/python3 - "$framework/Versions/A/Resources/Info.plist" "$name" <<'PY'
import plistlib, sys
plistlib.dump({"CFBundleExecutable": sys.argv[2], "CFBundleIdentifier": f"com.k2fsa.{sys.argv[2].replace('_', '-')}",
               "CFBundleName": sys.argv[2], "CFBundlePackageType": "FMWK", "CFBundleShortVersionString": "2.0.3",
               "CFBundleVersion": "2.0.3", "MinimumOSVersion": "26.0"}, open(sys.argv[1], "wb"))
PY
    ln -s A "$framework/Versions/Current"
    ln -s "Versions/Current/$name" "$framework/$name"
    ln -s Versions/Current/Resources "$framework/Resources"
}

if [[ ! -d "$vendor/sherpa_onnx.xcframework" || ! -d "$vendor/onnxruntime.xcframework" ]]; then
    fetch "$release/v2.0.3/$libs.tar.bz2" "$libs_sha" "$staging/libs.tar.bz2"
    fetch "$header_url" "$header_sha" "$staging/c-api.h"
    tar xjf "$staging/libs.tar.bz2" -C "$staging"
    make_framework onnxruntime "$staging/$libs/lib/libonnxruntime.dylib"
    make_framework sherpa_onnx "$staging/$libs/lib/libsherpa-onnx-c-api.dylib" "$staging/c-api.h"
    install_name_tool -change @rpath/libonnxruntime.dylib @rpath/onnxruntime.framework/Versions/A/onnxruntime \
        "$staging/frameworks/sherpa_onnx.framework/Versions/A/sherpa_onnx" 2>/dev/null
    for name in onnxruntime sherpa_onnx; do
        codesign --force --sign - "$staging/frameworks/$name.framework" 2>/dev/null
        rm -rf "$vendor/$name.xcframework"
        xcodebuild -create-xcframework -framework "$staging/frameworks/$name.framework" \
            -output "$vendor/$name.xcframework" >/dev/null
    done
fi

if [[ ! -f "$models/segmentation.onnx" ]] || ! matches "$segmentation_model_sha" "$models/segmentation.onnx"; then
    fetch "$release/speaker-segmentation-models/$segmentation.tar.bz2" "$segmentation_sha" "$staging/segmentation.tar.bz2"
    tar xjf "$staging/segmentation.tar.bz2" -C "$staging"
    cp "$staging/$segmentation/model.onnx" "$models/segmentation.onnx"
    matches "$segmentation_model_sha" "$models/segmentation.onnx" || { echo "segmentation checksum mismatch" >&2; exit 1; }
fi
fetch "$release/speaker-recongition-models/$embedding" "$embedding_sha" "$models/speaker-embedding.onnx"
printf 'sherpa-onnx listo en %s\n' "$vendor"
