/*
 * FFmpegを使った軽量再生エンジン
 *
 * 通信スレッド   : ワーカーの中継から読み、先読みバッファに貯める（映像と音声が別なら2本）
 * 展開スレッド   : MP4を分解して映像と音声を展開し、それぞれのバッファに貯める
 * 音声コールバック: 音声を取り出す。取り出した量が再生時刻の基準になる
 * メインスレッド : 再生時刻に合うコマを取り出して表示する
 *
 * 共有データはすべて1つのmutexで守る。
 */
#include "player.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <unistd.h>

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>

#ifdef __ALTIVEC__
#include <altivec.h>
#endif

#define VIDEO_IO    (4 * 1024 * 1024)   /* 通信の先読み量 */
#define AUDIO_IO    (1024 * 1024)
#define IO_CHUNK    32768
#define IO_RETRY    5
#define VIDEO_SLOTS PLAYER_SLOTS
#define VIDEO_CAP   (VIDEO_SLOTS - 1)   /* 展開済みのコマ数（約0.5秒分）。1つは表示中のコマに残す */
#define AUDIO_SECS  4
/* 継ぎ目をなめらかにする処理を、ほかのコマの元にならないコマでは省く。
 * 展開が約1割軽くなり、画質の差は平均55dB以上で見分けられない */
#define LOOP_FILTER AVDISCARD_NONREF
#define QUEUE_CAP   300                 /* 展開を待つ映像パケットの数（約10秒分） */

/* 通信1本分の先読みバッファ */
typedef struct {
    Player *player;
    char path[128];
    pthread_t thread;
    pthread_cond_t cond;        /* 通信スレッドが待つ */
    uint8_t *buf;
    int cap, head, count;
    int64_t read_pos;           /* 展開側が次に読む位置 */
    int64_t size;               /* ファイル全体の大きさ（不明なら0） */
    int restart;                /* read_posから取り直す */
    int done, failed;
    int fd;
} Source;

struct Player {
    pthread_mutex_t lock;
    pthread_cond_t cond;        /* 展開スレッドが待つ */
    int wait_audio;             /* 音声が減ったら起こしてほしい */
    pthread_t decode_thread;
    int quit;

    int port;
    Source source[2];           /* 0は映像（または一体型）、1は音声だけ */
    int sources;

    /* 映像 */
    uint8_t *vbuf[VIDEO_SLOTS];
    double vpts[VIDEO_SLOTS];
    int vhead, vcount, vheld;
    int width, height, stride;
    int show_first;         /* 頭出しの直後は、時刻を待たずに1コマ表示する */

    /* 音声（ステレオfloat） */
    float *abuf;
    int acap, ahead, acount, rate;
    double apts;            /* バッファ先頭の音声の時刻 */

    /* 再生時刻 */
    double clock;           /* 直近に取り出した音声の先頭時刻 */
    double clock_span;      /* そのとき取り出した長さ */
    double clock_wall;      /* そのときの実時刻 */

    int state, paused, filling, eof;
    int seek_req;
    double seek_to, duration;
    int shown, dropped, underruns;
};

static double now(void)
{
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return tv.tv_sec + tv.tv_usec / 1e6;
}

/* ---- 通信 ---- */

/* 指定位置からのHTTP要求を送り、本文の先頭まで読む。
 * 失敗時は-1、取り直しても無駄なエラー（4xx）なら-2 */
static int http_open(Source *s, int64_t from, int64_t *size)
{
    Player *p = s->player;
    struct sockaddr_in a;
    struct timeval tv = { 40, 0 };
    char head[2048], *q;
    int fd, n = 0, on = 1, status = 0;
    long long lo, hi, total;

    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_port = htons(p->port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
    if (connect(fd, (struct sockaddr *)&a, sizeof a) < 0) goto fail;

    /* 終了や頭出しのときに、待っているrecvを打ち切れるようにする */
    pthread_mutex_lock(&p->lock);
    s->fd = fd;
    if (p->quit) shutdown(fd, SHUT_RDWR);
    pthread_mutex_unlock(&p->lock);

    snprintf(head, sizeof head, "GET /%s HTTP/1.0\r\nHost: 127.0.0.1\r\nRange: bytes=%lld-\r\n\r\n",
             s->path, (long long)from);
    if (send(fd, head, strlen(head), 0) != (ssize_t)strlen(head)) goto fail;
    while (n < (int)sizeof head - 1) {
        if (recv(fd, head + n, 1, 0) != 1) goto fail;
        head[++n] = 0;
        if (n >= 4 && !memcmp(head + n - 4, "\r\n\r\n", 4)) break;
    }
    sscanf(head, "HTTP/%*s %d", &status);
    if (status == 206 && (q = strcasestr(head, "Content-Range:")) &&
        sscanf(q + 14, " bytes %lld-%lld/%lld", &lo, &hi, &total) == 3 && lo == from) {
        *size = total;
        return fd;
    }
    if (status == 200 && from == 0) {
        q = strcasestr(head, "Content-Length:");
        *size = q ? atoll(q + 15) : 0;
        return fd;
    }
fail:
    pthread_mutex_lock(&p->lock);
    s->fd = -1;
    close(fd);
    pthread_mutex_unlock(&p->lock);
    return status >= 400 && status < 500 ? -2 : -1;
}

static void *io_main(void *arg)
{
    Source *s = arg;
    Player *p = s->player;
    int64_t pos = 0, size;
    int fd = -1, retry = 0;

    pthread_mutex_lock(&p->lock);
    for (;;) {
        int tail, room, r;
        while (!p->quit && !s->restart && (s->done || s->count > s->cap - IO_CHUNK))
            pthread_cond_wait(&s->cond, &p->lock);
        if (p->quit) break;
        if (s->restart) {
            s->restart = s->done = s->failed = s->head = s->count = 0;
            pos = s->read_pos;
            retry = 0;
            if (fd >= 0) { s->fd = -1; close(fd); fd = -1; }
            pthread_cond_broadcast(&p->cond);
        }
        tail = (s->head + s->count) % s->cap;
        room = s->cap - s->count;
        if (room > s->cap - tail) room = s->cap - tail;
        if (room > IO_CHUNK) room = IO_CHUNK;
        pthread_mutex_unlock(&p->lock);

        /* 空き領域に触るのはこのスレッドだけなので、ロックせずに受信してよい */
        if (fd < 0) {
            size = 0;
            fd = http_open(s, pos, &size);
            if (fd >= 0 && size) {
                pthread_mutex_lock(&p->lock);
                s->size = size;
                pthread_cond_broadcast(&p->cond);
                pthread_mutex_unlock(&p->lock);
            }
        }
        r = fd >= 0 ? (int)recv(fd, s->buf + tail, room, 0) : fd;

        pthread_mutex_lock(&p->lock);
        if (s->restart || p->quit) continue;
        if (r > 0) {
            s->count += r;
            pos += r;
            retry = 0;
        } else {
            if (fd >= 0) { s->fd = -1; close(fd); }
            fd = -1;
            if (r == 0 && (!s->size || pos >= s->size)) {
                s->done = 1;
            } else if (r == -2 || ++retry > IO_RETRY) {
                s->done = s->failed = 1;
            } else {
                /* 途中で切れたら、少し待って続きから取り直す */
                struct timeval tv;
                struct timespec ts;
                gettimeofday(&tv, NULL);
                ts.tv_sec = tv.tv_sec + 1;
                ts.tv_nsec = tv.tv_usec * 1000;
                while (!p->quit && !s->restart &&
                       pthread_cond_timedwait(&s->cond, &p->lock, &ts) != ETIMEDOUT) ;
            }
        }
        pthread_cond_broadcast(&p->cond);
    }
    if (fd >= 0) { s->fd = -1; close(fd); }
    pthread_mutex_unlock(&p->lock);
    return NULL;
}

static int io_read(void *arg, uint8_t *out, int n)
{
    Source *s = arg;
    Player *p = s->player;
    int got;
    pthread_mutex_lock(&p->lock);
    while (!p->quit && (s->restart || (!s->count && !s->done)))
        pthread_cond_wait(&p->cond, &p->lock);
    if (p->quit) got = AVERROR_EXIT;
    else if (!s->count) got = s->failed ? AVERROR(EIO) : AVERROR_EOF;
    else {
        got = s->count < n ? s->count : n;
        if (got > s->cap - s->head) got = s->cap - s->head;
        memcpy(out, s->buf + s->head, got);
        s->head = (s->head + got) % s->cap;
        s->count -= got;
        s->read_pos += got;
        pthread_cond_signal(&s->cond);
    }
    pthread_mutex_unlock(&p->lock);
    return got;
}

static int64_t io_seek(void *arg, int64_t off, int whence)
{
    Source *s = arg;
    Player *p = s->player;
    int64_t ahead, result;
    pthread_mutex_lock(&p->lock);
    whence &= ~AVSEEK_FORCE;
    if (whence == AVSEEK_SIZE || whence == SEEK_END)
        while (!p->quit && !s->size && !s->done)
            pthread_cond_wait(&p->cond, &p->lock);
    if (whence == AVSEEK_SIZE) {
        result = s->size ? s->size : AVERROR(ENOSYS);
    } else {
        if (whence == SEEK_CUR) off += s->read_pos;
        if (whence == SEEK_END) off += s->size;
        ahead = off - s->read_pos;
        if (off < 0) {
            off = AVERROR(EINVAL);
        } else if (!s->restart && ahead >= 0 && ahead <= s->count) {
            /* 受信済みの範囲なら読み飛ばすだけ */
            s->head = (s->head + (int)ahead) % s->cap;
            s->count -= (int)ahead;
            s->read_pos = off;
        } else {
            s->read_pos = off;
            s->restart = 1;
            if (s->fd >= 0) shutdown(s->fd, SHUT_RDWR);
        }
        pthread_cond_signal(&s->cond);
        result = off;
    }
    pthread_mutex_unlock(&p->lock);
    return result;
}

/* ---- 展開 ---- */

#ifdef __ALTIVEC__
/* キャッシュ行が32バイトか（G4）。G5は128バイトで、dcbzは互換動作になり遅い */
static int short_cache_line(void)
{
    int64_t line = 0;
    int small = 0;
    size_t size = sizeof line;
    if (sysctlbyname("hw.cachelinesize", &line, &size, NULL, 0)) return 0;
    /* 32ビットで返るOSもある */
    if (size == sizeof small) memcpy(&small, &line, sizeof small);
    else small = (int)line;
    return small == 32;
}
#endif

/* YUV420を、OpenGLへ直接渡せるUYVYに並べ替える */
static void to_uyvy(uint8_t *dst, int stride, const AVFrame *f)
{
    int y, x;
#ifdef __ALTIVEC__
    static int g4 = -1;
    if (g4 < 0) g4 = short_cache_line();
#endif
    for (y = 0; y < f->height; y++) {
        const uint8_t *Y = f->data[0] + y * f->linesize[0];
        const uint8_t *U = f->data[1] + (y >> 1) * f->linesize[1];
        const uint8_t *V = f->data[2] + (y >> 1) * f->linesize[2];
        uint8_t *d = dst + y * stride;
#ifdef __ALTIVEC__
        /* FFmpegのコマは16バイト境界に揃い、行の余白も16の倍数分ある */
        if (!((uintptr_t)Y & 15) && !((uintptr_t)d & 31) && !(((uintptr_t)U | (uintptr_t)V) & 7)) {
            for (x = 0; x < f->width; x += 32) {
                if (g4) {   /* 全体を書き換えるので、メモリからの読み込みを省く */
                    __asm__ volatile ("dcbz 0,%0" : : "r" (d + x * 2) : "memory");
                    __asm__ volatile ("dcbz 0,%0" : : "r" (d + x * 2 + 32) : "memory");
                }
                __asm__ volatile ("dcbt 0,%0" : : "r" (Y + x + 96));
                vector unsigned char u = vec_perm(vec_ld(x / 2, U), vec_ld(x / 2 + 15, U), vec_lvsl(x / 2, U));
                vector unsigned char v = vec_perm(vec_ld(x / 2, V), vec_ld(x / 2 + 15, V), vec_lvsl(x / 2, V));
                vector unsigned char y0 = vec_ld(x, Y);
                vector unsigned char a = vec_mergeh(u, v), b = vec_mergel(u, v);
                vec_st(vec_mergeh(a, y0), x * 2, d);
                vec_st(vec_mergel(a, y0), x * 2 + 16, d);
                y0 = vec_ld(x + 16, Y);
                vec_st(vec_mergeh(b, y0), x * 2 + 32, d);
                vec_st(vec_mergel(b, y0), x * 2 + 48, d);
            }
            continue;
        }
#endif
        for (x = 0; x < f->width; x += 2) {
            d[0] = U[x >> 1];
            d[1] = Y[x];
            d[2] = V[x >> 1];
            d[3] = Y[x + 1 < f->width ? x + 1 : x];
            d += 4;
        }
    }
}

/* 十分に貯まったら再生を始める。ロック中に呼ぶ */
static void check_filled(Player *p)
{
    int video_ok = !p->width || p->vcount >= VIDEO_CAP / 2;
    int audio_ok = !p->rate || p->acount >= p->rate / 4;
    if (p->filling && ((video_ok && audio_ok) || p->vcount == VIDEO_CAP || p->eof)) {
        p->filling = 0;
        p->clock_wall = now();
    }
}

static double position(Player *p)
{
    double t = 0;
    if (!p->paused && !p->filling) {
        t = now() - p->clock_wall;
        /* 音声があるときは、取り出した分より先には進めない */
        if (p->rate && t > p->clock_span) t = p->clock_span;
        if (t < 0) t = 0;
    }
    return p->clock + t;
}

static void push_video(Player *p, AVFrame *f, double pts, double from)
{
    int slot;
    if (f->format != AV_PIX_FMT_YUV420P && f->format != AV_PIX_FMT_YUVJ420P) return;
    if (pts < from - 0.02) return;              /* 頭出しの位置より前 */
    if (f->width != p->width || f->height != p->height) return;     /* 途中で寸法は変わらない前提 */

    pthread_mutex_lock(&p->lock);
    while (!p->quit && !p->seek_req && p->vcount == VIDEO_CAP)
        pthread_cond_wait(&p->cond, &p->lock);
    if (!p->quit && !p->seek_req) {
        slot = (p->vhead + p->vcount) % VIDEO_SLOTS;
        pthread_mutex_unlock(&p->lock);
        to_uyvy(p->vbuf[slot], p->stride, f);
        pthread_mutex_lock(&p->lock);
        p->vpts[slot] = pts;
        p->vcount++;
        check_filled(p);
    }
    pthread_mutex_unlock(&p->lock);
}

static void push_audio(Player *p, AVFrame *f, double pts, double from)
{
    const float *l, *r;
    int i = 0, n = f->nb_samples;
    if (f->format != AV_SAMPLE_FMT_FLTP) return;
    if (pts + (double)n / p->rate <= from) return;
    if (pts < from) i = (int)((from - pts) * p->rate);
    l = (const float *)f->extended_data[0];
    r = f->channels > 1 ? (const float *)f->extended_data[1] : l;

    pthread_mutex_lock(&p->lock);
    while (i < n && !p->quit && !p->seek_req) {
        if (p->acount == p->acap) {
            pthread_cond_wait(&p->cond, &p->lock);
            continue;
        }
        if (p->acount == 0) p->apts = pts + (double)i / p->rate;
        for (; i < n && p->acount < p->acap; i++, p->acount++) {
            int t = (p->ahead + p->acount) % p->acap;
            p->abuf[t * 2] = l[i];
            p->abuf[t * 2 + 1] = r[i];
        }
        check_filled(p);
    }
    pthread_mutex_unlock(&p->lock);
}

static AVCodecContext *open_decoder(AVFormatContext *fmt, int index)
{
    AVCodecParameters *par = fmt->streams[index]->codecpar;
    AVCodec *codec = avcodec_find_decoder(par->codec_id);
    AVCodecContext *x = codec ? avcodec_alloc_context3(codec) : NULL;
    if (!x) return NULL;
    x->thread_count = 1;
    x->skip_loop_filter = LOOP_FILTER;
    if (avcodec_parameters_to_context(x, par) < 0 || avcodec_open2(x, codec, NULL) < 0)
        avcodec_free_context(&x);
    return x;
}

/* 1パケットを展開してバッファへ入れる。pktがNULLなら残りを出し切る */
static void decode_packet(Player *p, AVCodecContext *x, AVPacket *pkt, AVFrame *frame,
                          AVRational tb, double from)
{
    avcodec_send_packet(x, pkt);
    while (avcodec_receive_frame(x, frame) >= 0) {
        double pts = frame->best_effort_timestamp * av_q2d(tb);
        if (x->codec_type == AVMEDIA_TYPE_VIDEO) push_video(p, frame, pts, from);
        else push_audio(p, frame, pts, from);
    }
}

/* 通信1本をFFmpegの入力として開く。形式はmp4と決まっており、
 * 寸法なども先頭の情報で分かるので、内容の解析は省く */
static AVFormatContext *open_input(Source *s)
{
    AVFormatContext *fmt = avformat_alloc_context();
    AVIOContext *io = avio_alloc_context(av_malloc(IO_CHUNK), IO_CHUNK, 0, s, io_read, NULL, io_seek);
    fmt->pb = io;
    if (avformat_open_input(&fmt, NULL, av_find_input_format("mov"), NULL) < 0) {
        av_freep(&io->buffer);
        avio_context_free(&io);
        return NULL;
    }
    return fmt;
}

static void close_input(AVFormatContext *fmt)
{
    AVIOContext *io;
    if (!fmt) return;
    io = fmt->pb;
    avformat_close_input(&fmt);     /* 自前のioは解放されない */
    av_freep(&io->buffer);
    avio_context_free(&io);
}

static AVCodecContext *find_stream(AVFormatContext *fmt, enum AVMediaType type, int *index)
{
    AVCodecContext *x;
    int i;
    for (i = 0; fmt && i < (int)fmt->nb_streams; i++)
        if (fmt->streams[i]->codecpar->codec_type == type && (x = open_decoder(fmt, i))) {
            *index = i;
            return x;
        }
    return NULL;
}

static void seek_input(AVFormatContext *fmt, int index, double to)
{
    av_seek_frame(fmt, index, (int64_t)(to / av_q2d(fmt->streams[index]->time_base)), AVSEEK_FLAG_BACKWARD);
}

static void *decode_main(void *arg)
{
    Player *p = arg;
    AVFormatContext *vf = open_input(&p->source[0]);
    AVFormatContext *af = p->sources > 1 ? open_input(&p->source[1]) : vf;     /* 一体型なら同じもの */
    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    AVPacket *queue[QUEUE_CAP];         /* 音声を先に確保するため、映像はここで待たせる */
    int qhead = 0, qcount = 0, vdone = 0, adone = 0;
    int vi = -1, ai = -1, i, ok;
    double from = 0;
    AVCodecContext *vx = find_stream(vf, AVMEDIA_TYPE_VIDEO, &vi);
    AVCodecContext *ax = find_stream(af, AVMEDIA_TYPE_AUDIO, &ai);

    ok = vx && vx->width > 0 && vx->height > 0 && vx->width <= 2048 && vx->height <= 2048
         && (p->sources == 1 || ax);
    pthread_mutex_lock(&p->lock);
    if (ok) {
        p->width = vx->width;
        p->height = vx->height;
        p->stride = ((p->width + 31) & ~31) * 2;
        for (i = 0; i < VIDEO_SLOTS; i++)       /* グラフィックチップに直接読ませるため、ページ境界に揃える */
            if (!(p->vbuf[i] = valloc(p->stride * p->height))) ok = 0;
        if (ax && ax->sample_rate > 0) {
            p->acap = ax->sample_rate * AUDIO_SECS;
            if ((p->abuf = malloc(p->acap * 2 * sizeof(float)))) p->rate = ax->sample_rate;
            else ok = 0;
        }
        /* 分割されたMP4では全体の長さが書かれておらず、索引から求めた映像の長さを使う */
        if (vf->duration > 0) p->duration = vf->duration / (double)AV_TIME_BASE;
        else if (vf->streams[vi]->duration > 0)
            p->duration = vf->streams[vi]->duration * av_q2d(vf->streams[vi]->time_base);
    }
    p->state = ok ? PLAYER_READY : PLAYER_ERROR;

    while (ok && !p->quit) {
        int audio_low, r;
        if (p->seek_req) {
            while (p->vheld && !p->quit) pthread_cond_wait(&p->cond, &p->lock);
            from = p->seek_to;
            p->seek_req = 0;
            p->vcount = p->acount = p->eof = 0;
            p->filling = p->show_first = 1;
            p->state = PLAYER_READY;
            p->clock = from;
            p->clock_span = 0;
            pthread_mutex_unlock(&p->lock);
            seek_input(vf, vi, from);
            if (af != vf) seek_input(af, ai, from);
            avcodec_flush_buffers(vx);
            if (ax) avcodec_flush_buffers(ax);
            for (; qcount; qcount--, qhead = (qhead + 1) % QUEUE_CAP) av_packet_free(&queue[qhead]);
            vdone = adone = 0;
            pthread_mutex_lock(&p->lock);
            continue;
        }
        /* 音声が約1秒分たまるまで読み進め、それから映像を展開する */
        audio_low = !adone && p->rate && p->acount < p->rate;
        if (p->eof || (!audio_low && ((p->vcount == VIDEO_CAP && qcount) || (vdone == 2 && !adone)))) {
            p->wait_audio = 1;
            pthread_cond_wait(&p->cond, &p->lock);
            p->wait_audio = 0;
            continue;
        }
        /* 遅れているときは、画質を少し落として追いつく */
        if (!p->filling && p->vcount == 0 && p->shown > 0) {
            vx->skip_loop_filter = AVDISCARD_ALL;
            vx->skip_frame = AVDISCARD_NONREF;
        } else if (p->vcount > VIDEO_CAP / 2) {
            vx->skip_loop_filter = LOOP_FILTER;
            vx->skip_frame = AVDISCARD_DEFAULT;
        }
        pthread_mutex_unlock(&p->lock);

        if ((audio_low && (af != vf || qcount < QUEUE_CAP)) || (!vdone && !qcount)) {
            AVFormatContext *in = audio_low ? af : vf;
            r = av_read_frame(in, pkt);
            if (r < 0) {
                if (in == vf) vdone = 1;
                if (in == af) {
                    adone = 1;
                    if (ax) decode_packet(p, ax, NULL, frame, af->streams[ai]->time_base, from);
                }
            } else if (in == vf && pkt->stream_index == vi) {
                AVPacket *copy = av_packet_clone(pkt);
                if (copy) queue[(qhead + qcount++) % QUEUE_CAP] = copy;
            } else if (in == af && pkt->stream_index == ai) {
                decode_packet(p, ax, pkt, frame, af->streams[ai]->time_base, from);
            }
            av_packet_unref(pkt);
        } else if (qcount) {
            AVPacket *next = queue[qhead];
            qhead = (qhead + 1) % QUEUE_CAP;
            qcount--;
            decode_packet(p, vx, next, frame, vf->streams[vi]->time_base, from);
            av_packet_free(&next);
        }
        /* 映像が終わったら、デコーダに残っているコマを1回だけ出し切る */
        if (vdone == 1 && !qcount) {
            decode_packet(p, vx, NULL, frame, vf->streams[vi]->time_base, from);
            vdone = 2;
        }
        pthread_mutex_lock(&p->lock);
        if (vdone == 2 && !qcount && (adone || !p->rate || af == vf) && !p->seek_req) {
            p->eof = 1;
            if (p->source[0].failed || p->source[1].failed) p->state = PLAYER_ERROR;
            check_filled(p);
        }
    }
    pthread_mutex_unlock(&p->lock);

    for (; qcount; qcount--, qhead = (qhead + 1) % QUEUE_CAP) av_packet_free(&queue[qhead]);
    av_frame_free(&frame);
    av_packet_free(&pkt);
    avcodec_free_context(&vx);
    avcodec_free_context(&ax);
    if (af != vf) close_input(af);
    close_input(vf);
    return NULL;
}

/* ---- 呼び出し側の窓口 ---- */

static int start_source(Player *p, const char *path, int cap)
{
    Source *s = &p->source[p->sources];
    s->player = p;
    s->fd = -1;
    s->cap = cap;
    strncpy(s->path, path, sizeof s->path - 1);
    pthread_cond_init(&s->cond, NULL);
    s->buf = malloc(cap);
    if (!s->buf || pthread_create(&s->thread, NULL, io_main, s)) {
        free(s->buf);
        pthread_cond_destroy(&s->cond);
        return -1;
    }
    p->sources++;
    return 0;
}

Player *player_open(int port, const char *path, const char *audio_path, double start)
{
    Player *p = calloc(1, sizeof *p);
    if (!p) return NULL;
    av_log_set_level(AV_LOG_ERROR);
    pthread_mutex_init(&p->lock, NULL);
    pthread_cond_init(&p->cond, NULL);
    p->port = port;
    p->filling = p->show_first = 1;
    if (start > 0) {
        p->seek_to = p->clock = start;
        p->seek_req = 1;
    }
    if (start_source(p, path, VIDEO_IO) ||
        (audio_path && start_source(p, audio_path, AUDIO_IO)) ||
        pthread_create(&p->decode_thread, NULL, decode_main, p)) {
        p->decode_thread = 0;
        player_close(p);
        return NULL;
    }
    return p;
}

void player_close(Player *p)
{
    int i;
    if (!p) return;
    pthread_mutex_lock(&p->lock);
    p->quit = 1;
    for (i = 0; i < p->sources; i++) {
        if (p->source[i].fd >= 0) shutdown(p->source[i].fd, SHUT_RDWR);
        pthread_cond_broadcast(&p->source[i].cond);
    }
    pthread_cond_broadcast(&p->cond);
    pthread_mutex_unlock(&p->lock);
    if (p->decode_thread) pthread_join(p->decode_thread, NULL);
    for (i = 0; i < p->sources; i++) {
        pthread_join(p->source[i].thread, NULL);
        pthread_cond_destroy(&p->source[i].cond);
        free(p->source[i].buf);
    }
    for (i = 0; i < VIDEO_SLOTS; i++) free(p->vbuf[i]);
    free(p->abuf);
    pthread_cond_destroy(&p->cond);
    pthread_mutex_destroy(&p->lock);
    free(p);
}

#define LOCKED(type, expr) \
    type v_; pthread_mutex_lock(&p->lock); v_ = (expr); pthread_mutex_unlock(&p->lock); return v_

int player_state(Player *p)
{
    LOCKED(int, p->state == PLAYER_READY && p->eof && !p->seek_req && !p->vcount && !p->acount
                ? PLAYER_ENDED : p->state);
}
int player_buffering(Player *p) { LOCKED(int, p->filling || p->seek_req); }
int player_sample_rate(Player *p) { LOCKED(int, p->rate); }
double player_duration(Player *p) { LOCKED(double, p->duration); }
double player_position(Player *p) { LOCKED(double, p->seek_req ? p->seek_to : position(p)); }
int player_paused(Player *p) { LOCKED(int, p->paused); }

void player_set_paused(Player *p, int paused)
{
    pthread_mutex_lock(&p->lock);
    if (paused != p->paused) {
        p->clock = position(p);
        p->clock_span = 0;
        p->clock_wall = now();
        p->paused = paused;
        pthread_cond_broadcast(&p->cond);
    }
    pthread_mutex_unlock(&p->lock);
}

void player_seek(Player *p, double seconds)
{
    pthread_mutex_lock(&p->lock);
    if (p->duration > 0 && seconds > p->duration - 0.5) seconds = p->duration - 0.5;
    if (seconds < 0) seconds = 0;
    p->seek_to = seconds;
    p->seek_req = 1;
    pthread_cond_broadcast(&p->cond);
    pthread_mutex_unlock(&p->lock);
}

void player_read_audio(Player *p, float *out, int frames)
{
    int got = 0;
    pthread_mutex_lock(&p->lock);
    if (p->rate && !p->paused && !p->filling && !p->seek_req) {
        double start = p->acount ? p->apts : p->clock + p->clock_span;
        while (got < frames && p->acount > 0) {
            int n = frames - got;
            if (n > p->acount) n = p->acount;
            if (n > p->acap - p->ahead) n = p->acap - p->ahead;
            memcpy(out + got * 2, p->abuf + p->ahead * 2, n * 2 * sizeof(float));
            p->ahead = (p->ahead + n) % p->acap;
            p->acount -= n;
            got += n;
        }
        p->apts += (double)got / p->rate;
        p->clock = start;
        /* 音声が終わったあとに残った映像も流れるよう、最後は無音でも時刻を進める */
        p->clock_span = (double)(p->eof ? frames : got) / p->rate;
        p->clock_wall = now();
        if (got < frames && !p->eof) {
            p->filling = 1;     /* 足りなくなったので、貯まるまで待つ */
            p->clock += p->clock_span;
            p->clock_span = 0;
            p->underruns++;
        }
        /* 毎回起こすと無駄が大きいので、音声の補充が必要なときだけ起こす */
        if (p->wait_audio && p->acount < p->rate / 2) pthread_cond_broadcast(&p->cond);
    }
    pthread_mutex_unlock(&p->lock);
    memset(out + got * 2, 0, (frames - got) * 2 * sizeof(float));
}

int player_next_frame(Player *p, PlayerFrame *frame)
{
    double t;
    int due = 0;
    pthread_mutex_lock(&p->lock);
    if (p->vcount && !p->vheld && !p->seek_req) {
        t = position(p);
        /* 表示時刻を過ぎたコマは、最新の1つを残して飛ばす */
        while (!p->show_first && p->vcount > 1 && p->vpts[(p->vhead + 1) % VIDEO_SLOTS] <= t) {
            p->vhead = (p->vhead + 1) % VIDEO_SLOTS;
            p->vcount--;
            p->dropped++;
            pthread_cond_broadcast(&p->cond);
        }
        if (p->show_first || p->vpts[p->vhead] <= t) {
            frame->pixels = p->vbuf[p->vhead];
            frame->width = p->width;
            frame->height = p->height;
            frame->stride = p->stride;
            frame->slot = p->vhead;
            p->show_first = 0;
            p->vheld = due = 1;
        }
    }
    pthread_mutex_unlock(&p->lock);
    return due;
}

void player_release_frame(Player *p)
{
    pthread_mutex_lock(&p->lock);
    if (p->vheld) {
        p->vheld = 0;
        p->vhead = (p->vhead + 1) % VIDEO_SLOTS;
        p->vcount--;
        p->shown++;
        pthread_cond_broadcast(&p->cond);
    }
    pthread_mutex_unlock(&p->lock);
}

void player_stats(Player *p, int *shown, int *dropped, int *underruns)
{
    pthread_mutex_lock(&p->lock);
    *shown = p->shown;
    *dropped = p->dropped;
    *underruns = p->underruns;
    pthread_mutex_unlock(&p->lock);
}
