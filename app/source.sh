#!/bin/bash
# 公開用のソース一式を作る（新しいMac上で実行する）
#   使い方: bash source.sh <ffmpegとquickjsのtar.xzがあるフォルダ> <出力先>
set -e
OUT=$(cd "$2" && pwd)
TAR=$(cd "$1" && pwd)
cd "$(dirname "$0")"
V=$(plutil -extract CFBundleShortVersionString raw Info.plist)
N="PPCTube-$V-src"
T=$(mktemp -d)
mkdir -p "$T/$N/third-party"
cp -R main.m player.c player.h worker.py tiger_compat.h Info.plist PPCTube.icns icon.py \
    build.sh runtime.sh ffmpeg.sh quickjs.sh dmg.sh source.sh en.lproj licenses \
    LICENSE.txt BUILDING.txt "Read Me.txt" "$T/$N/"
(cd "$TAR" && shasum -a 256 -c -) <<'SUM'
f9514e0d3515aee5a271283df71636e1d1ff7274b15853bcd84e144be416ab07  ffmpeg-4.4.5.tar.xz
b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a  quickjs-2026-06-04.tar.xz
SUM
cp "$TAR/ffmpeg-4.4.5.tar.xz" "$TAR/quickjs-2026-06-04.tar.xz" "$T/$N/third-party/"
COPYFILE_DISABLE=1 tar --no-xattrs --uid 0 --gid 0 --uname root --gname wheel -czf "$OUT/$N.tar.gz" -C "$T" "$N"
rm -rf "$T"
ls -la "$OUT/$N.tar.gz"
