/*
 * FFmpegを使った軽量再生エンジン（画面と音声の出力は呼び出し側が受け持つ）
 *
 * gcc 14でコンパイルするplayer.cと、gcc 4.0でコンパイルするmain.mの境界なので、
 * ここにはFFmpegやCocoaの型を出さない。
 */
#ifndef PLAYER_H
#define PLAYER_H

typedef struct Player Player;

#define PLAYER_SLOTS 16

typedef struct {
    const void *pixels;     /* UYVY（1画素2バイト） */
    int width, height;
    int stride;             /* 1行のバイト数 */
    int slot;               /* バッファの番号（0からPLAYER_SLOTS-1）。同じ番号なら同じ場所 */
} PlayerFrame;

enum { PLAYER_OPENING = 0, PLAYER_READY = 1, PLAYER_ENDED = 2, PLAYER_ERROR = -1 };

/* http://127.0.0.1:port/path を開く。すぐに戻り、準備は裏で進む。
 * 音声が別のファイルならaudio_pathに指定する（一体ならNULL）。startは開始位置（秒） */
Player *player_open(int port, const char *path, const char *audio_path, double start);
void player_close(Player *p);

int player_state(Player *p);
int player_buffering(Player *p);
int player_sample_rate(Player *p);      /* 音声がなければ0 */
double player_duration(Player *p);
double player_position(Player *p);

void player_set_paused(Player *p, int paused);
int player_paused(Player *p);
void player_seek(Player *p, double seconds);

/* 音声出力のコールバックから呼ぶ。ステレオfloatをframes個書き込む */
void player_read_audio(Player *p, float *out, int frames);

/* 表示時刻が来たコマがあれば1を返す。使い終わったらplayer_release_frameを呼ぶ。
 * グラフィックチップが直接読めるよう、中身は次のコマをreleaseするまで書き換えない */
int player_next_frame(Player *p, PlayerFrame *frame);
void player_release_frame(Player *p);

/* 計測用：表示したコマ数、間に合わず飛ばしたコマ数、音声が途切れた回数 */
void player_stats(Player *p, int *shown, int *dropped, int *underruns);

#endif
