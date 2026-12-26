# -*- coding: utf-8 -*-
"""PPC向けYouTubeクライアントの常駐ワーカー。

GUIとは標準入出力のタブ区切りテキスト（UTF-8、1行1件）でやり取りする。

GUI -> ワーカー
    LIST <番号> search <検索語>     検索して最初の10件を返す
    LIST <番号> channel <ID>        チャンネルの新しい動画を10件返す
    MORE <番号>                 同じ一覧の続きを10件返す
    THUMBS <動画ID> ...         サムネイルだけを用意する（履歴の表示用）
    PREPARE <動画ID>            再生URLを先読みする（失敗しても通知しない）
    PLAY <動画ID> <画質>        再生URLを用意して返す（画質は720、480、360、240）
    UPDATE check|install        yt-dlpの新しい版を調べる／入れる
    REVERT                      入れた版を消し、内蔵の版に戻す（次の起動から）
    QUIT                        終了する

ワーカー -> GUI
    READY <yt-dlpの版> <あとから入れた版なら1>
    ITEM <番号> <動画ID> <秒数> <チャンネルID> <チャンネル> <タイトル>
    END <番号> <今回の件数> <続きがありそうなら1>
    THUMB <動画ID> <画像ファイルのパス>
    PREPARED <動画ID>
    PLAYURL <動画ID> <画質> <ローカルURL> [音声のローカルURL]
        映像と音声が別々の形式では、URLを2つ返す
    ERROR <対象> <メッセージ> <offlineかother>    対象は「番号」または「動画ID」
    UPDATE none|available|progress|done|error|reverted <内容>

このファイルは、部品の準備にも使う。
    worker.py --trim <extractorのフォルダ>    YouTube以外のサイト用の部品を除く
    worker.py --prepare <フォルダ>            新しいyt-dlpを整え、動くか試す
"""
import gzip
import hashlib
import heapq
import http.client
import http.server
import importlib.util
import itertools
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile

# IPv6の経路が不通の環境で長時間待たされるのを避けるため、IPv4だけを使う
_getaddrinfo = socket.getaddrinfo
socket.getaddrinfo = lambda h, p, f=0, *a, **k: _getaddrinfo(h, p, socket.AF_INET, *a, **k)

# 置き場所と言語はアプリから環境変数で受け取る
BASE = os.environ.get('PPCTUBE_DATA') or os.path.expanduser('~/Library/Caches/PPCTube')
QJS = os.environ.get('PPCTUBE_QJS') or os.path.join(os.path.dirname(os.path.abspath(__file__)), 'qjs')
LANG = 'ja' if os.environ.get('PPCTUBE_LANG') == 'ja' else 'en'
NO_FORMAT = {'ja': 'この動画には、対応している形式がありません',
             'en': 'This video has no format that PPCTube can play'}[LANG]
OFFLINE = {'ja': 'インターネットに接続できません。ネットワークを確認してください',
           'en': "Can't connect to the Internet. Please check your network"}[LANG]
# あとから入れたyt-dlpの置き場所。版ごとのフォルダに分ける
PARTS = os.environ.get('PPCTUBE_PARTS') or os.path.expanduser(
    '~/Library/Application Support/PPCTube/Components')
THUMB_DIR = os.path.join(BASE, 'thumbs')
THUMB_LIMIT = 20 * 1024 * 1024      # 画像キャッシュの上限（20MB）
THUMB_MAX = 512 * 1024              # 1枚の上限。これを超える画像は捨てる
PLAYERS_KEEP = 6                    # 前処理済みプレイヤーを残す数（1つ約5MB）
URL_MARGIN = 600                    # 期限切れのこの秒数前に再生URLを捨てる
ID_RE = re.compile(r'^[0-9A-Za-z_-]{11}$')
CHANNEL_RE = re.compile(r'^UC[0-9A-Za-z_-]{22}$')
PAGE = 10                           # 一覧を1回に送る件数

CHUNK = 4 * 1024 * 1024             # YouTubeへ1回に要求する量

# 画質ごとの形式の候補（先頭から順に試す）。18だけが映像と音声の一体型。
# 60コマの形式（298など）は負荷が倍ほどになるので使わず、1つ下の画質にする
QUALITIES = {
    '720': (('136', '140'), ('135', '140'), ('18',), ('134', '140'), ('133', '140')),
    '480': (('135', '140'), ('18',), ('134', '140'), ('133', '140')),
    '360': (('18',), ('134', '140'), ('133', '140')),
    '240': (('133', '140'), ('18',), ('134', '140')),
}

# 数字が小さいほど優先
P_PLAY, P_LIST, P_PREPARE = 0, 1, 2

_out_lock = threading.Lock()


def emit(*fields):
    """1行をGUIへ送る。タブと改行は区切りと衝突するので空白に置き換える。"""
    line = '\t'.join(re.sub(r'[\t\r\n]+', ' ', str(f)) for f in fields) + '\n'
    with _out_lock:
        sys.stdout.buffer.write(line.encode('utf-8', 'replace'))
        sys.stdout.buffer.flush()


def log(message):
    sys.stderr.write('%s %s\n' % (time.strftime('%H:%M:%S'), message))
    sys.stderr.flush()


class QuietLogger:
    """yt-dlpの出力を標準出力（GUIとの通信路）に混ぜない。"""

    def debug(self, msg):
        pass

    info = warning = debug

    def error(self, msg):
        log(msg)


# ---- yt-dlpの読み込みと更新 ----

def version_key(text):
    return tuple(int(n) for n in re.findall(r'\d+', text))


def bundled_version():
    spec = importlib.util.find_spec('yt_dlp')
    with open(os.path.join(os.path.dirname(spec.origin), 'version.py'), encoding='utf-8') as f:
        return re.search(r"__version__ = '([\d.]+)'", f.read()).group(1)


def installed_versions():
    """あとから入れた版を、新しい順に返す。"""
    try:
        names = os.listdir(PARTS)
    except OSError:
        return []
    names = [n for n in names if re.match(r'^\d[\d.]*$', n)]
    return sorted(names, key=version_key, reverse=True)


def load_ytdlp():
    """使えるうちで最も新しいyt-dlpを読み込む。（版, あとから入れた版か）を返す。"""
    bundled = bundled_version()
    shutil.rmtree(os.path.join(PARTS, 'new'), ignore_errors=True)   # 更新の途中で終わったときの残り
    for version in installed_versions():
        folder = os.path.join(PARTS, version)
        if version_key(version) <= version_key(bundled):
            shutil.rmtree(folder, ignore_errors=True)   # アプリの方が新しくなった
            continue
        sys.path.insert(0, folder)
        try:
            make_ydls()
            return version, True
        except Exception as e:
            log('yt-dlp %s を読み込めないため、使いません: %r' % (version, e))
            sys.path.remove(folder)
            for name in [m for m in sys.modules if m.split('.')[0] in ('yt_dlp', 'yt_dlp_ejs')]:
                del sys.modules[name]
            shutil.rmtree(folder, ignore_errors=True)
    return bundled, False


def make_ydls():
    """解析用と一覧用のYoutubeDLを作る。"""
    from yt_dlp import YoutubeDL
    from yt_dlp.extractor import youtube
    from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP
    # 前処理済みプレイヤーを保存して、2回目以降の解析を速くする
    if not hasattr(EJSBaseJCP, '_ENABLE_PREPROCESSED_PLAYER_CACHE'):
        log('このyt-dlpにはプレイヤーのキャッシュ設定がありません')
    EJSBaseJCP._ENABLE_PREPROCESSED_PLAYER_CACHE = True
    common = {
        'quiet': True, 'no_warnings': True, 'logger': QuietLogger(),
        'source_address': '0.0.0.0', 'socket_timeout': 20,
        'cachedir': os.path.join(BASE, 'cache'),
        'js_runtimes': {'quickjs': {'path': QJS}},
    }
    ydl = YoutubeDL(dict(
        common, format='18/bestvideo[vcodec^=avc1]/best', noplaylist=True), auto_init=False)
    # 画面と同じ言語を指定する。日本語で英語のままにすると、題名が英語に自動翻訳されて届く
    flat = YoutubeDL(dict(common, extract_flat=True, skip_download=True,
                          extractor_args={'youtube': {'lang': [LANG]}}), auto_init=False)
    # ほかのサイト用の部品は読み込まない（起動が速くなり、アプリにも入れずに済む）
    for y in (ydl, flat):
        for ie in (youtube.YoutubeSearchIE, youtube.YoutubeTabIE, youtube.YoutubeIE):
            y.add_info_extractor(ie())
    return ydl, flat


def trim(root):
    """YouTube以外のサイト用の部品を除く。"""
    make_ydls()
    from yt_dlp.extractor import generic    # noqa: F401  共通処理から使われることがある
    root = os.path.realpath(root)
    used = {os.path.realpath(m.__file__) for m in list(sys.modules.values()) if getattr(m, '__file__', None)}
    keep = {'__init__.py', 'extractors.py', '_extractors.py', 'lazy_extractors.py', 'youtube'}
    if not any(u.startswith(root + os.sep) for u in used):
        raise RuntimeError('別のyt-dlpを読み込んでいます')
    for name in os.listdir(root):
        path = os.path.join(root, name)
        if name in keep or path in used or any(u.startswith(path + os.sep) for u in used):
            continue
        if os.path.isdir(path):
            shutil.rmtree(path)
        else:
            os.remove(path)


def prepare(folder):
    """受け取った版を整え、実際に検索と解析ができるか試す。更新時に別プロセスで動かす。"""
    import compileall
    import py_compile
    sys.path.insert(0, folder)
    trim(os.path.join(folder, 'yt_dlp', 'extractor'))
    compileall.compile_dir(folder, quiet=2, invalidation_mode=py_compile.PycInvalidationMode.UNCHECKED_HASH)
    print('PREPARED', flush=True)
    ydl, flat = make_ydls()
    entries = iter(flat.extract_info('ytsearchall:big buck bunny', download=False, process=False)['entries'])
    # 1本だけ見られない動画のこともあるので、3本まで試す
    for e in itertools.islice((e for e in entries if ID_RE.match(e.get('id') or '')), 3):
        try:
            info = ydl.extract_info('https://www.youtube.com/watch?v=' + e['id'], download=False)
            url = Resolver.pick_formats(info)['18' if '18' in Resolver.pick_formats(info) else '133']
            request = urllib.request.Request(url[1], headers=dict(url[2], Range='bytes=0-1023'))
            with urllib.request.urlopen(request, timeout=30) as r:
                if len(r.read()) == 1024:
                    print('OK', flush=True)
                    return
        except Exception as error:
            log('更新の確認 %s %r' % (e['id'], error))
    raise RuntimeError('新しい版でも動画を解析できません')


class Updater:
    """PyPIからyt-dlpの新しい版を受け取り、動くことを確かめてから切り替える。"""

    TEXT = {
        'ja': {'python': 'この版のPPCTubeでは、新しい部品を使えません。PPCTubeの新しい版を入れてください',
               'broken': '新しい部品は動かなかったため、これまでの版を使い続けます',
               'hash': '受け取ったファイルが壊れています。もう一度お試しください',
               'download': '受け取っています… %d%%', 'prepare': '新しい部品を準備しています…（数分かかります）',
               'test': '新しい部品で再生できるか確かめています…（数分かかります）'},
        'en': {'python': "This version of PPCTube can't use the new components. Please get a newer PPCTube",
               'broken': "The new components didn't work, so PPCTube will keep using the current ones",
               'hash': 'The downloaded file is damaged. Please try again',
               'download': 'Downloading… %d%%', 'prepare': 'Preparing the new components… (takes a few minutes)',
               'test': 'Testing the new components… (takes a few minutes)'},
    }[LANG]

    def __init__(self):
        self.lock = threading.Lock()
        self.child = None

    def start(self, mode):
        threading.Thread(target=self.run, args=(mode,), daemon=True).start()

    def run(self, mode):
        if not self.lock.acquire(blocking=False):
            return
        try:
            self.update(mode)
        except Exception as e:
            log('更新 %r' % e)
            emit('UPDATE', 'error', Resolver.describe(e))
        finally:
            self.lock.release()

    @staticmethod
    def get(url):
        """httpsで取得する。途中経過を出せるよう、応答をそのまま返す。"""
        if not url.startswith(('https://pypi.org/', 'https://files.pythonhosted.org/')):
            raise ValueError('配布元が違います: ' + url)
        return urllib.request.urlopen(urllib.request.Request(
            url, headers={'Accept-Encoding': 'gzip', 'User-Agent': 'PPCTube'}), timeout=30)

    def package(self, path):
        with self.get('https://pypi.org/pypi/%s/json' % path) as r:
            data = r.read()
            if r.headers.get('Content-Encoding') == 'gzip':
                data = gzip.decompress(data)
        data = json.loads(data)
        wheel = next(u for u in data['urls'] if u['packagetype'] == 'bdist_wheel' and not u['yanked'])
        return data['info'], wheel

    def download(self, wheel, path, progress):
        digest, done = hashlib.sha256(), 0
        with self.get(wheel['url']) as r, open(path, 'wb') as f:
            while True:
                data = r.read(65536)
                if not data:
                    break
                f.write(data)
                digest.update(data)
                if progress and done * 10 // wheel['size'] != (done + len(data)) * 10 // wheel['size']:
                    emit('UPDATE', 'progress', self.TEXT['download'] % ((done + len(data)) * 100 // wheel['size']))
                done += len(data)
        if digest.hexdigest() != wheel['digests']['sha256']:
            raise ValueError(self.TEXT['hash'])

    @staticmethod
    def extract(path, folder, package):
        with zipfile.ZipFile(path) as z:
            for name in z.namelist():
                parts = name.split('/')
                if parts[0] == package and '..' not in parts:
                    z.extract(name, folder)
                elif re.match(r'^[\w.-]+\.dist-info$', parts[0]) and re.search(r'licen[sc]e', parts[-1], re.I):
                    with open(os.path.join(folder, package + '-LICENSE.txt'), 'wb') as f:
                        f.write(z.read(name))

    def update(self, mode):
        current = resolver.version
        info, wheel = self.package('yt-dlp')
        latest = info['version']
        if version_key(latest) <= version_key(current):
            emit('UPDATE', 'none', current)
            return
        need = re.search(r'>=\s*3\.(\d+)', info.get('requires_python') or '')
        if need and int(need.group(1)) > sys.version_info[1]:
            raise RuntimeError(self.TEXT['python'])
        if mode == 'check':
            emit('UPDATE', 'available', latest)
            return

        # 2つの部品は、版の組み合わせが決まっている
        ejs = next(m.group(1) for m in (re.match(r'yt-dlp-ejs==([\d.]+)', r) for r in info['requires_dist']) if m)
        work = os.path.join(PARTS, 'new')
        shutil.rmtree(work, ignore_errors=True)
        os.makedirs(work)
        try:
            file = os.path.join(work, 'part.zip')
            self.download(wheel, file, True)
            emit('UPDATE', 'progress', self.TEXT['prepare'])
            self.extract(file, work, 'yt_dlp')
            self.download(self.package('yt-dlp-ejs/' + ejs)[1], file, False)
            self.extract(file, work, 'yt_dlp_ejs')
            os.remove(file)
            # 再生中の動画を妨げないよう、低い優先度で動かす
            self.child = subprocess.Popen(
                ['/usr/bin/nice', '-n', '15', sys.executable, '-I', '-B', os.path.abspath(__file__), '--prepare', work],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True)
            timer = threading.Timer(900, self.stop)
            timer.start()
            last = ''
            for line in self.child.stdout:
                last = line.strip()
                if last == 'PREPARED':
                    emit('UPDATE', 'progress', self.TEXT['test'])
            code = self.child.wait()
            timer.cancel()
            if code != 0 or last != 'OK':
                raise RuntimeError(self.TEXT['broken'])
            final = os.path.join(PARTS, latest)
            shutil.rmtree(final, ignore_errors=True)
            os.rename(work, final)
        finally:
            shutil.rmtree(work, ignore_errors=True)
        # 使用中の版は、読み込み済みでも後から開くファイルがあるので、ここでは消さない
        for version in installed_versions():
            if version not in (latest, current):
                shutil.rmtree(os.path.join(PARTS, version), ignore_errors=True)
        emit('UPDATE', 'done', latest)

    def revert(self):
        if not self.lock.acquire(blocking=False):
            return
        try:
            shutil.rmtree(PARTS, ignore_errors=True)
            emit('UPDATE', 'reverted', resolver.bundled)
        finally:
            self.lock.release()

    def stop(self):
        p = self.child
        if p is not None and p.poll() is None:
            p.kill()


class Resolver:
    """検索と解析を1本のスレッドで、優先度の高い順に処理する。"""

    def __init__(self):
        self.jobs = []
        self.count = itertools.count()
        self.cond = threading.Condition()
        self.infos = {}             # 動画ID -> (期限, {形式: URL}, HTTPヘッダ)
        self.latest_list = None     # 最後に要求された一覧の番号
        self.entries = None         # 表示中の一覧の続きを取り出すイテレータ
        self.list_channel = ('', '')
        self.latest_play = None
        self.extract_lock = threading.Lock()
        self.preparing = None       # 先読み中の動画ID
        self.cancelled = False      # 先読みを中止したか
        self.solver = None          # 実行中のQuickJSのプロセス
        self.version = None         # 使用中のyt-dlpの版
        self.bundled = None         # アプリに内蔵の版

    def add(self, priority, kind, *args):
        with self.cond:
            if kind == 'list':
                self.latest_list = args[0]
                # 新しい一覧を開いたら、前の一覧の先読みは不要
                self.jobs = [j for j in self.jobs if j[0] != P_PREPARE]
                heapq.heapify(self.jobs)
            elif kind == 'play':
                self.latest_play = args[0]
                # 再生を最優先し、ほかの動画の先読みは中止する
                self.jobs = [j for j in self.jobs if j[0] != P_PREPARE]
                heapq.heapify(self.jobs)
                if self.preparing and self.preparing != args[0]:
                    self.cancelled = True
                    self.kill_solver()
            heapq.heappush(self.jobs, (priority, next(self.count), kind, args))
            self.cond.notify()

    def kill_solver(self):
        p = self.solver
        if p is not None and p.poll() is None:
            p.kill()

    def patch_solver(self):
        """QuickJSのプロセスを覚えておき、先読みを途中で止められるようにする。"""
        from yt_dlp.extractor.youtube.jsc._builtin import quickjs
        original, resolver = quickjs.Popen, self

        class TrackedPopen(original):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, **kwargs)
                with resolver.cond:
                    resolver.solver = self
                    if resolver.cancelled:
                        resolver.kill_solver()

        quickjs.Popen = TrackedPopen

    def run(self):
        # importが重いので、このスレッドで行う
        self.bundled = bundled_version()    # 新しい版を読み込む前に調べる
        self.version, updated = load_ytdlp()
        self.ydl, self.flat = make_ydls()
        self.patch_solver()
        emit('READY', self.version, int(updated))
        while True:
            with self.cond:
                while not self.jobs:
                    self.cond.wait()
                _, _, kind, args = heapq.heappop(self.jobs)
            try:
                getattr(self, 'do_' + kind)(*args)
            except Exception as e:
                log('%s %r: %r' % (kind, args, e))
                if kind != 'prepare':
                    text = self.describe(e)
                    emit('ERROR', args[0], text, 'offline' if text == OFFLINE else 'other')

    @staticmethod
    def describe(e):
        text = re.sub(r'\x1b\[[0-9;]*m', '', str(e))
        if 'Requested format is not available' in text:
            return NO_FORMAT
        if re.search(r'getaddrinfo|nodename nor servname|unreachable|timed out|Connection refused', text):
            return OFFLINE
        return re.sub(r'^(ERROR:\s*)?(\[[\w:]+\]\s*[\w-]+:\s*)?', '', text)[:300]

    def do_list(self, number, kind, value):
        if number != self.latest_list:
            return
        self.entries = None
        if kind == 'channel':
            url = 'https://www.youtube.com/channel/%s/videos' % value
        else:
            url = 'ytsearchall:' + value
        # process=Falseなら、必要になった分だけYouTubeから取り寄せる
        result = self.flat.extract_info(url, download=False, process=False)
        name = result.get('channel') or result.get('uploader') or ''
        self.list_channel = (value, name) if kind == 'channel' else ('', '')
        self.entries = iter(result.get('entries') or [])
        self.send_page(number)

    def do_more(self, number):
        if number == self.latest_list and self.entries is not None:
            self.send_page(number)

    def send_page(self, number):
        ids = []
        while len(ids) < PAGE:
            e = next(self.entries, None)
            if e is None:
                self.entries = None
                break
            if not ID_RE.match(e.get('id') or ''):
                continue
            ids.append(e['id'])
            emit('ITEM', number, e['id'], int(e.get('duration') or 0),
                 e.get('channel_id') or self.list_channel[0],
                 e.get('channel') or e.get('uploader') or self.list_channel[1],
                 e.get('title') or '')
        emit('END', number, len(ids), int(self.entries is not None))
        threading.Thread(target=fetch_thumbs, args=(ids,), daemon=True).start()

    def do_prepare(self, video_id):
        with self.cond:
            self.preparing, self.cancelled = video_id, False
        try:
            self.resolve(video_id)
        finally:
            with self.cond:
                self.preparing, self.cancelled = None, False
        emit('PREPARED', video_id)

    def do_play(self, video_id, quality):
        # 待っている間に別の動画が選ばれたら、古い要求は捨てる
        if video_id != self.latest_play:
            return
        urls = self.resolve(video_id)[1]
        for formats in QUALITIES[quality]:
            if all(f in urls for f in formats):
                emit('PLAYURL', video_id, quality, *(
                    'http://127.0.0.1:%d/%s.%s.mp4' % (PORT, video_id, f) for f in formats))
                return
        raise ValueError(NO_FORMAT)

    @staticmethod
    def pick_formats(info):
        """使える形式のURLを選ぶ。音声が複数の言語にある場合は、元の言語を優先する。"""
        best = {}
        for f in info.get('formats') or [info]:
            base, _, variant = str(f.get('format_id')).partition('-')
            if base not in ('18', '133', '134', '135', '136', '140') or 'drc' in variant:
                continue
            if f.get('protocol') != 'https' or not f.get('url'):
                continue
            rank = f.get('language_preference') or -1
            if base not in best or rank > best[base][0]:
                best[base] = (rank, f['url'], f.get('http_headers') or {})
        return best

    def resolve(self, video_id, force=False):
        """再生URLを返す。期限内なら保存済みのものを使う。"""
        with self.extract_lock:
            hit = self.infos.get(video_id)
            if hit and not force and hit[0] - URL_MARGIN > time.time():
                return hit
            t = time.time()
            info = self.ydl.extract_info(
                'https://www.youtube.com/watch?v=' + video_id, download=False)
            if self.cancelled:
                raise RuntimeError('先読みを中止しました')     # 不完全な結果は使わない
            best = self.pick_formats(info)
            if not best:
                raise ValueError(NO_FORMAT)
            urls = {f: b[1] for f, b in best.items()}
            expire = min(int((urllib.parse.parse_qs(urllib.parse.urlsplit(u).query).get('expire')
                              or [time.time() + 3600])[0]) for u in urls.values())
            hit = (expire, urls, next(iter(best.values()))[2])
            self.infos[video_id] = hit
            log('解析 %s %.1f秒' % (video_id, time.time() - t))
            trim_players()
            return hit


class Relay(http.server.BaseHTTPRequestHandler):
    """QuickTimeからのHTTP要求を、新しいTLSでYouTubeへ中継する。"""

    def log_message(self, *args):
        pass

    def do_HEAD(self):
        self.relay(False)

    def do_GET(self):
        self.relay(True)

    def open_upstream(self, video_id, itag, first, last):
        for attempt in (0, 1):
            _, urls, headers = resolver.resolve(video_id, force=attempt > 0)
            headers = dict(headers, Range='bytes=%d-%d' % (first, last))
            try:
                return urllib.request.urlopen(
                    urllib.request.Request(urls[itag], headers=headers), timeout=30)
            except urllib.error.HTTPError as e:
                # 403は再生URLの失効が考えられるので、1回だけ解析し直す
                if e.code != 403 or attempt:
                    raise
                log('403のため再解析します: ' + video_id)

    def relay(self, with_body):
        """要求された位置から末尾までを、数MBずつに分けて取り寄せて流す。

        一度に全体を要求すると、YouTube側で速度を制限されることがある。
        """
        m = re.match(r'^/([0-9A-Za-z_-]{11})\.(\d+)\.mp4$', self.path)
        # GUIが要求した動画だけを中継する
        info = m and resolver.infos.get(m.group(1))
        if not info or m.group(2) not in info[1]:
            self.send_error(404)
            return
        video_id, itag = m.groups()
        start = re.match(r'^bytes=(\d+)-', self.headers.get('Range') or '')
        pos = first = int(start.group(1)) if start else 0
        total = None
        try:
            while total is None or pos < total:
                with self.open_upstream(video_id, itag, pos, pos + CHUNK - 1) as upstream:
                    if total is None:
                        size = re.search(r'/(\d+)$', upstream.headers.get('Content-Range') or '')
                        if not size:
                            raise ValueError('大きさが分かりません')
                        total = int(size.group(1))
                        self.send_response(206 if start else 200)
                        self.send_header('Content-Type', 'video/mp4')
                        self.send_header('Accept-Ranges', 'bytes')
                        self.send_header('Content-Length', str(total - first))
                        if start:
                            self.send_header('Content-Range', 'bytes %d-%d/%d' % (first, total - 1, total))
                        self.end_headers()
                        if not with_body:
                            return
                    before = pos
                    while True:
                        data = upstream.read(65536)
                        if not data:
                            break
                        self.wfile.write(data)
                        pos += len(data)
                    if pos == before:
                        raise ValueError('データが届きません')
        except (BrokenPipeError, ConnectionResetError):
            pass            # 再生をやめたときの切断は正常
        except Exception as e:
            log('中継 %s.%s %r' % (video_id, itag, e))
            if total is None:
                self.send_error(e.code if isinstance(e, urllib.error.HTTPError) else 502)
            # 途中で切れた場合は、再生側が続きから取り直す


def fetch_thumbs(ids):
    """1本の接続を使い回して、サムネイルを順に取得する。"""
    conn = None
    for video_id in ids:
        path = os.path.join(THUMB_DIR, video_id + '.jpg')
        try:
            if os.path.exists(path):
                os.utime(path)      # 最近使ったものとして残す
            else:
                if conn is None:
                    conn = http.client.HTTPSConnection('i.ytimg.com', timeout=15)
                conn.request('GET', '/vi/%s/mqdefault.jpg' % video_id)
                r = conn.getresponse()
                data = r.read(THUMB_MAX + 1)
                if r.status != 200 or len(data) > THUMB_MAX or data[:2] != b'\xff\xd8':
                    raise ValueError('画像が不正です HTTP %d' % r.status)
                tmp = '%s.%d.tmp' % (path, threading.get_ident())
                with open(tmp, 'wb') as f:
                    f.write(data)
                os.replace(tmp, path)
            emit('THUMB', video_id, path)
        except Exception as e:
            log('サムネイル %s %r' % (video_id, e))
            if conn is not None:
                conn.close()
                conn = None
    if conn is not None:
        conn.close()
    trim_thumbs()


def trim_thumbs():
    """画像キャッシュが上限を超えたら、古いものから消す。"""
    files = []
    for name in os.listdir(THUMB_DIR):
        if not name.endswith('.jpg'):
            continue
        p = os.path.join(THUMB_DIR, name)
        try:
            st = os.stat(p)
        except OSError:
            continue
        files.append((st.st_mtime, st.st_size, p))
    total = sum(f[1] for f in files)
    for _, size, p in sorted(files):
        if total <= THUMB_LIMIT:
            break
        try:
            os.remove(p)
        except OSError:
            continue
        total -= size


def trim_players():
    """前処理済みプレイヤーのうち、最近使っていないものを消す。"""
    folder = os.path.join(BASE, 'cache', 'challenge-solver')
    files = []
    try:
        for name in os.listdir(folder):
            path = os.path.join(folder, name)
            st = os.stat(path)
            if name.startswith('player') and os.path.isfile(path):
                files.append((max(st.st_atime, st.st_mtime), path))
        for _, path in sorted(files, reverse=True)[PLAYERS_KEEP:]:
            os.remove(path)
            log('古いプレイヤーを消しました: ' + os.path.basename(path))
    except OSError as e:
        if not isinstance(e, FileNotFoundError):
            log('キャッシュの整理 %r' % e)


def watch_parent(parent):
    """GUIが異常終了したら、残らずに終わる。

    TigerのNSTaskではパイプの書き込み側が子にも残り、標準入力が閉じないことがある。
    """
    while os.getppid() == parent:
        time.sleep(3)
    resolver.kill_solver()
    updater.stop()
    os._exit(0)


def main():
    global PORT, resolver, updater
    os.makedirs(THUMB_DIR, exist_ok=True)
    resolver = Resolver()
    updater = Updater()
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Relay)
    server.daemon_threads = True
    PORT = server.server_port
    threading.Thread(target=server.serve_forever, daemon=True).start()
    threading.Thread(target=resolver.run, daemon=True).start()
    threading.Thread(target=watch_parent, args=(os.getppid(),), daemon=True).start()

    # GUIが終了すると標準入力が閉じるので、ワーカーも終わる
    for raw in sys.stdin.buffer:
        f = raw.decode('utf-8', 'replace').rstrip('\r\n').split('\t')
        if f[0] == 'QUIT':
            break
        if f[0] == 'LIST' and len(f) == 4 and f[2] == 'search' and f[3].strip():
            resolver.add(P_LIST, 'list', f[1], 'search', f[3].strip()[:200])
        elif f[0] == 'LIST' and len(f) == 4 and f[2] == 'channel' and CHANNEL_RE.match(f[3]):
            resolver.add(P_LIST, 'list', f[1], 'channel', f[3])
        elif f[0] == 'MORE' and len(f) == 2:
            resolver.add(P_LIST, 'more', f[1])
        elif f[0] == 'THUMBS' and len(f) > 1:
            ids = [i for i in f[1:] if ID_RE.match(i)]
            threading.Thread(target=fetch_thumbs, args=(ids,), daemon=True).start()
        elif f[0] == 'PREPARE' and len(f) == 2 and ID_RE.match(f[1]):
            resolver.add(P_PREPARE, 'prepare', f[1])
        elif f[0] == 'PLAY' and len(f) == 3 and ID_RE.match(f[1]) and f[2] in QUALITIES:
            resolver.add(P_PLAY, 'play', f[1], f[2])
        elif f[0] == 'UPDATE' and len(f) == 2 and f[1] in ('check', 'install') and resolver.version:
            updater.start(f[1])
        elif f[0] == 'REVERT' and resolver.version:
            updater.revert()
        else:
            log('不明な要求: %r' % f)
    resolver.kill_solver()
    updater.stop()
    os._exit(0)     # 解析中でも待たずに終了する


if __name__ == '__main__':
    if sys.argv[1:2] == ['--trim']:
        trim(sys.argv[2])
    elif sys.argv[1:2] == ['--prepare']:
        prepare(sys.argv[2])
    else:
        main()
