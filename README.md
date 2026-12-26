# PPCTube

A lightweight YouTube player for PowerPC Macs running Mac OS X 10.4 Tiger.

PowerPC Mac（Mac OS X 10.4 Tiger）向けの軽いYouTubeプレーヤーです。[日本語の説明](#日本語)

![PPCTube playing Big Buck Bunny on an iBook G4](docs/screenshot.png)

## Download

- https://github.com/watermark-hd/PPCTube/releases/latest
- On AquaFox or other old browsers, use this lighter page: https://github.com/watermark-hd/PPCTube/releases/expanded_assets/v0.6

`PPCTube-0.6.dmg` is the app. `PPCTube-0.6-src.tar.gz` is the source, including the FFmpeg and QuickJS sources used to build it.

## Features

- Search, 10 videos at a time, with thumbnails
- 360p playback, 480p and 720p for faster Macs, or 240p to keep your Mac cooler
- Full screen, seeking, volume
- Search history, viewing history, and bookmarks for videos and channels (kept on your Mac only, no Google account)
- English and Japanese
- Everything is built in: no QuickTime Pro, VLC or Python to install

## Requirements

- G4 or later processor (AltiVec is required, so no G3)
- Mac OS X 10.4 Tiger. Leopard is untested.
- Internet connection

Tested on an iBook G4 1.2 GHz, a PowerBook G4 (version 0.5) and an iMac G5 1.8 GHz. 720p is meant for a G5; on the iBook G4 it uses all of the CPU, so 480p is a better choice there.

## How to use

1. Copy PPCTube to your Applications folder and open it.
2. Type something in the search field and press Return.
3. Double-click a video to play it.

The first video can take up to 2 minutes to start. After that it is usually about 20 seconds. It can be slow again now and then, when YouTube serves a new version of its player.

### If videos stop playing

YouTube changes from time to time. When a video fails, PPCTube checks PyPI for a newer [yt-dlp](https://github.com/yt-dlp/yt-dlp) and offers to install it. The new version is verified and tested on your Mac before PPCTube switches to it. You can also choose **PPCTube > Update YouTube Components…** yourself.

## How it works

- `app/main.m`: the Cocoa app (Objective-C 1.0, gcc 4.0)
- `app/worker.py`: a background Python 3.12 process that runs yt-dlp with QuickJS, and relays the video from YouTube over modern TLS to the player on localhost
- `app/player.c`: the playback engine (FFmpeg 4.4.5 with AltiVec, OpenGL and CoreAudio)

On the iBook G4, total CPU use is about 53% at 360p and 38% at 240p. Decoding with QuickTime took 79% at 360p.

See [app/BUILDING.txt](app/BUILDING.txt) for build steps. Comments in the source are in Japanese.

## 日本語

検索、再生（標準の360p、高画質の480pと720p、省エネの240p）、全画面、検索履歴、視聴履歴、動画とチャンネルのブックマークに対応しています。必要な部品はすべて内蔵しているので、ほかに入れるものはありません。Googleアカウントは使わず、履歴とブックマークはMacの中だけに保存します。

- **ダウンロード**：[Releases](https://github.com/watermark-hd/PPCTube/releases/latest)から`PPCTube-0.6.dmg`を選びます。
- **必要な環境**：G4以降のプロセッサ、Mac OS X 10.4 Tiger、インターネット接続（Leopardは未確認）。720pはG5向けで、G4では480pまでがおすすめです
- **使い方**：「アプリケーション」フォルダにコピーして開き、検索して、動画をダブルクリックします。
- **最初の1本**：始まるまで2分ほどかかることがあります。2本目からは20秒ほどです。
- **再生できなくなったら**：PPCTubeメニューの「YouTubeを読み取る部品を更新…」を選んでください。再生に失敗したときは、自動でも新しい版を調べて案内します。

## License

PPCTube is released under the [MIT License](LICENSE). The app also includes FFmpeg (LGPL 2.1 or later), Python, yt-dlp, QuickJS, OpenSSL and others; see [app/licenses/README.txt](app/licenses/README.txt).

PPCTube is not affiliated with or endorsed by YouTube or Google. Please check YouTube's terms of service before using it.

Screenshot: *Big Buck Bunny* © Blender Foundation, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).

Developer: watermark_hd, https://oldmac.policy-log.jp/
