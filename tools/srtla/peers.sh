#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build/peers
if [[ $1 == belabox* ]]; then
    repo=.build/peers/srtla
    revision=37862da3d0c13b46956efd3f88877053293d97d6
    if [[ ! -d "$repo/.git" ]]; then
        git clone --quiet https://github.com/BELABOX/srtla.git "$repo"
    fi
    for file in common.c common.h srtla_rec.c; do
        git -C "$repo" show "$revision:$file" > ".build/peers/$file"
    done
    sed -i '' 's/= INADDR_ANY;/= htonl(INADDR_LOOPBACK);/' .build/peers/srtla_rec.c
    clang -O2 -Inative -DVERSION="\"$revision\"" .build/peers/{srtla_rec,common}.c -o .build/peers/belabox
fi
if [[ $1 == *patched ]]; then
    xc=${MOBLIN_SRT_XCFRAMEWORK:-$(find "$HOME/Library/Developer/Xcode/DerivedData" -path '*/Moblin-*/SourcePackages/artifacts/srtswift/libsrt/libsrt.xcframework' -print -quit)}
    lib="$xc/ios-arm64_x86_64-maccatalyst"
    [[ -f "$lib/libsrt.a" ]] || { echo "Resolve Moblin's Xcode packages first" >&2; exit 1; }
    xcrun clang -O2 -target "$(uname -m)-apple-ios16.0-macabi" -I"$lib/Headers" native/receiver.c "$lib/libsrt.a" "$xc/../../../datachannel/libdatachannel/libdatachannel.xcframework/ios-arm64_x86_64-maccatalyst/libdatachannel.a" -lc++ -framework Security -framework CoreFoundation -o .build/peers/patched
fi
