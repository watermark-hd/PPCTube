#!/bin/bash
# FFmpegの必要な部分だけを組み立てる（G4で40分前後）
#   使い方: bash ffmpeg.sh <ffmpeg-4.4.5のフォルダ> <出力先>
set -e
SRC=$(cd "$1" && pwd)
mkdir -p "$2"
cd "$2"
"$SRC/configure" --cc=gcc-14 --disable-everything --disable-programs --disable-doc \
    --disable-network --disable-autodetect --disable-iconv --disable-avdevice --disable-avfilter \
    --disable-swscale --disable-swresample --disable-postproc --enable-altivec \
    --enable-demuxer=mov --enable-decoder='h264,aac' --enable-parser='h264,aac' \
    --enable-protocol='file,http,tcp,pipe' --extra-cflags='-mcpu=7450 -maltivec -mabi=altivec'
gmake
