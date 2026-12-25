#!/bin/bash
# 配布用のディスクイメージを作る（Tiger上で、build.shのあとに実行する）
set -e
cd "$(dirname "$0")"
V=$(defaults read "$PWD/build/PPCTube.app/Contents/Info" CFBundleShortVersionString)
rm -rf build/dmg "build/PPCTube-$V.dmg"
mkdir -p build/dmg
cp -Rp build/PPCTube.app build/dmg/
# テキストエディットが文字コードを判別できるよう、UTF-16にする
iconv -f UTF-8 -t UTF-16 "Read Me.txt" > "build/dmg/Read Me.txt"
ln -s /Applications build/dmg/Applications
hdiutil create -quiet -srcfolder build/dmg -volname PPCTube -format UDZO -imagekey zlib-level=9 "build/PPCTube-$V.dmg"
rm -rf build/dmg
ls -la "build/PPCTube-$V.dmg"
