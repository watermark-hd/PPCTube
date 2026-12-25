#!/bin/bash
# アプリに内蔵する部品（Python、yt-dlp、QuickJS、証明書、ライセンス）を build/runtime にまとめる
#   Tiger上で実行する。部品を新しくしたときだけ実行し直せばよい
set -e
cd "$(dirname "$0")"
PY=${PYTHON_HOME:-$HOME/Applications/apython312}
YT=${YTDLP_SITE:-$HOME/Developer/PPCTube/ytnew/lib/python3.12/site-packages}
QJS=${QJS:-$HOME/Developer/PPCTube/qjs}
CERT=${CERT:-/usr/local/etc/openssl@3/cert.pem}
FFSRC=${FFSRC:-$HOME/Developer/PPCTube/src/ffmpeg-4.4.5}
OUT=build/runtime
rm -rf "$OUT"
mkdir -p "$OUT/python/bin" "$OUT/python/lib/python3.12/site-packages" "$OUT/Licenses"
L="$OUT/python/lib"

# Python本体と標準ライブラリ。開発用の部品や、使わない大きな部品は除く
cp -p "$PY/bin/python3.12" "$OUT/python/bin/"
cp -Rp "$PY/lib/_vendor" "$L/"
rm -f "$L"/_vendor/libreadline* "$L"/_vendor/libgdbm*
for f in "$PY"/lib/python3.12/*; do
    case "$(basename "$f")" in
        site-packages|config-3.12*|__pycache__|test|idlelib|tkinter|turtle*|lib2to3|ensurepip|pydoc*|unittest|venv|curses|dbm) ;;
        *) cp -Rp "$f" "$L/python3.12/" ;;
    esac
done
rm -f "$L"/python3.12/lib-dynload/{readline,_gdbm,_dbm,_curses,_curses_panel,_tkinter,_test,xx}*

# yt-dlp。YouTube以外のサイト用の部品は除く
S="$L/python3.12/site-packages"
cp -Rp "$YT/yt_dlp" "$YT/yt_dlp_ejs" "$S/"
find "$OUT/python" -name __pycache__ -type d -prune -exec rm -rf {} \;
P="$OUT/python/bin/python3.12"
"$P" -I -B worker.py --trim "$S/yt_dlp/extractor"
# 起動を速くするため、先に変換しておく。コピーで日付が変わっても有効な形式にする
# -B：変換中にPython自身が書く控えには組み立て場所の絶対パスが入るので、書かせない
"$P" -I -B -m compileall -q -f --invalidation-mode unchecked-hash "$L/python3.12" || echo "一部のファイルは変換できませんでした（動作には影響しません）"

# QuickJS。/usr/local の部品を参照しないようにする
cp -p "$QJS" "$OUT/qjs"
chmod u+w "$OUT/qjs"
for lib in $(otool -L "$OUT/qjs" | awk '/\/usr\/local\//{print $1}'); do
    cp -L "$lib" "$OUT/"
    chmod u+w "$OUT/$(basename "$lib")"
    install_name_tool -id "@executable_path/$(basename "$lib")" "$OUT/$(basename "$lib")"
    install_name_tool -change "$lib" "@executable_path/$(basename "$lib")" "$OUT/qjs"
done
cp -L "$CERT" "$OUT/cert.pem"

# ライセンス
cp "$PY/lib/python3.12/LICENSE.txt" "$OUT/Licenses/Python.txt"
cp "$FFSRC/COPYING.LGPLv2.1" "$OUT/Licenses/FFmpeg-LGPLv2.1.txt"
for d in "$YT"/yt_dlp-*.dist-info "$YT"/yt_dlp_ejs-*.dist-info; do
    find "$d" -type f \( -iname '*licen*' -o -iname '*unlicen*' -o -iname '*third*' \) | while read f; do
        cp "$f" "$OUT/Licenses/$(basename "$d" .dist-info | sed 's/-.*//')-$(basename "$f" .txt).txt"
    done
done
cp licenses/*.txt "$OUT/Licenses/" 2>/dev/null || true

# 組み立てたMacのフォルダ名（ユーザー名を含む）を取り除く
find "$OUT" -type f \( -name '*.so' -o -name '*.dylib' \) -exec chmod u+w {} \; -exec strip -S -x {} \;
chmod u+w "$P"; strip -S "$P"
# Python本体に埋め込まれた文字列は、長さを変えずに置き換える（起動には使われない）
HOME_DIR="$HOME" perl -0777 -pi -e '$h = $ENV{HOME_DIR}; $n = substr("/usr/local/build/" . "x" x length($h), 0, length($h)); s/\Q$h\E/$n/g' "$P"
strip -S -x "$OUT/qjs"
sed "s#/Users/[A-Za-z0-9._-]*#/usr/local#g" "$L"/python3.12/_sysconfigdata__darwin_darwin.py > "$OUT/sys.tmp"
mv "$OUT/sys.tmp" "$L/python3.12/_sysconfigdata__darwin_darwin.py"
"$P" -I -B -m compileall -q -f --invalidation-mode unchecked-hash "$L/python3.12/_sysconfigdata__darwin_darwin.py"
echo "ユーザー名を含むファイル: $(grep -rl "$HOME" "$OUT" | wc -l | tr -d ' ')"; grep -rl "$HOME" "$OUT" | head -5

# iBookにしかない部品への参照が残っていないか調べる
bad=$(find "$OUT" -type f \( -name '*.so' -o -name '*.dylib' -o -name qjs -o -name python3.12 \) -exec otool -L {} \; |
      awk '/^\t/{print $1}' | grep -vE '^(/usr/lib/|/System/|@loader_path/|@executable_path/)' | sort -u) || true
echo "外部への参照: ${bad:-なし}"
du -sk "$OUT" | awk '{print "大きさ: " int($1/1024) "MB"}'
ls "$OUT" "$OUT/Licenses"
