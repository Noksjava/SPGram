#!/usr/bin/env bash
set -euo pipefail

tool_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
ffmpeg="$(cd -- "$1" && pwd)"
prefix="$(cd -- "$2" && pwd)"
output="${3:-$tool_dir/../lib/spgram-video}"
archives=()
for lib in avformat avcodec swscale swresample avutil; do
    archives+=("$ffmpeg/lib$lib/lib$lib.a")
done
"$CC" -static -s -O2 -I"$ffmpeg" "$tool_dir/direct-video.c" "${archives[@]}" \
    -L"$prefix/lib" -ldav1d -ltheoradec -ltheoraenc -lvorbisenc -lvorbis -logg -lz -lm -pthread -o "$output"
