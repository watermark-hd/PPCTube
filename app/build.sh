#!/bin/sh
# Tiger上でPPCTube.appを組み立てる
#   画面側  : 標準のgcc 4.0と10.4u SDK
#   再生部品: gcc 14と、~/Developer/PPCTube/src/ffdec にビルド済みのFFmpeg 4.4.5
set -e
cd "$(dirname "$0")"
SDK=/Developer/SDKs/MacOSX10.4u.sdk
FF=${FFDEC:-$HOME/Developer/PPCTube/src/ffdec}
GCC14=/usr/local/bin/gcc-14
APP=build/PPCTube.app
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
$GCC14 -std=gnu99 -Wall -Wno-deprecated-declarations -O2 -mcpu=7450 -maltivec -mabi=altivec \
    -I"$FF" -I"$FF/../ffmpeg-4.4.5" -c -o build/player.o player.c
/usr/bin/gcc-4.0 -Wall -Os -arch ppc -isysroot "$SDK" -mmacosx-version-min=10.4 -c -o build/main.o main.m
# gcc 14が生成した補助関数を解決するため、リンクはgcc 14で行う
$GCC14 -static-libgcc -isysroot "$SDK" -mmacosx-version-min=10.4 \
    -o "$APP/Contents/MacOS/PPCTube" build/main.o build/player.o \
    "$FF/libavformat/libavformat.a" "$FF/libavcodec/libavcodec.a" "$FF/libavutil/libavutil.a" -lm \
    -framework Cocoa -framework OpenGL -framework AudioUnit -framework CoreAudio -framework Carbon
RES="$APP/Contents/Resources"
strip -S "$APP/Contents/MacOS/PPCTube"      # 組み立てたMacのフォルダ名を取り除く
cp worker.py PPCTube.icns "$RES/"
cp Info.plist "$APP/Contents/"

# 文言の表。日本語版は、英語版の左側（日本語）をそのまま訳にして作る
mkdir -p "$RES/en.lproj" "$RES/ja.lproj"
iconv -f UTF-8 -t UTF-16 en.lproj/Localizable.strings > "$RES/en.lproj/Localizable.strings"
sed 's/^\("[^"]*"\) = .*/\1 = \1;/' en.lproj/Localizable.strings | iconv -f UTF-8 -t UTF-16 > "$RES/ja.lproj/Localizable.strings"

# 内蔵の部品（runtime.shで作ったもの）を入れる
[ -d build/runtime ] || bash runtime.sh
for part in build/runtime/*; do
    rm -rf "$RES/$(basename "$part")"
    cp -Rp "$part" "$RES/"
done
cp licenses/*.txt "$RES/Licenses/"
cp LICENSE.txt "$RES/Licenses/PPCTube.txt"
touch "$APP"
echo "完成: $APP"
