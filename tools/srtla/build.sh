#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
kit="$root/Moblin/Media/HaishinKit"
srtla="$root/Moblin/Media/Srtla"
sources=Sources/Harness/Moblin
mkdir -p "$sources"
for source in "$root"/Moblin/Media/AdaptiveBitrate/{AdaptiveBitrate,AdaptiveBitrateSrtFight,AdaptiveBitrateSrtBelabox}.swift "$srtla"/{Client,Common}/*.swift "$srtla"/Server/SrtlaServerClient*.swift \
    "$kit"/Srt/{SrtSender,SrtPerformanceData}.swift "$kit"/Util/{ByteReader,ByteWriter,Atomic}.swift \
    "$kit"/Extension/ExpressibleByIntegerLiteral+Extension.swift "$root"/Moblin/Various/SimpleTimer.swift; do
    ln -sf "$source" "$sources/"
done
swift build -c release
if [[ ${1:-} == live ]]; then
    clang -O2 native/health.c $(pkg-config --cflags --libs libavformat libavcodec libavutil) -o .build/health
    clang -O2 native/encode.c $(pkg-config --cflags --libs libavformat libavcodec libavutil libswscale x264) \
        -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation -o .build/encode
fi
