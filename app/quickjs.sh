#!/bin/bash
# Tiger用のQuickJSを組み立てる。Tigerにない関数はtiger_compat.hで補う
#   使い方: bash quickjs.sh <quickjs-2026-06-04のフォルダ>
set -e
COMPAT="$(cd "$(dirname "$0")" && pwd)/tiger_compat.h"
cd "$1"
# QuickJSのMakefileはCCに空白があると失敗するので、1語で呼べる中継を作る
printf '#!/bin/sh\nexec gcc-14 -include "%s" "$@"\n' "$COMPAT" > tiger-cc
chmod +x tiger-cc
gmake CONFIG_DARWIN=y CONFIG_CLANG= CONFIG_LTO= CC=./tiger-cc HOST_CC=gcc-14 \
    LIBS="-lm -lpthread -ldl -latomic" qjs
