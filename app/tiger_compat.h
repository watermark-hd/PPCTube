/* Tiger(10.4)にない clock_gettime を補う互換ヘッダ */
#ifndef TIGER_COMPAT_H
#define TIGER_COMPAT_H
#include <time.h>
#include <sys/time.h>
#include <mach/mach_time.h>
#ifndef CLOCK_REALTIME
#define CLOCK_REALTIME 0
#define CLOCK_MONOTONIC 1
typedef int clockid_t;
static inline int clock_gettime(clockid_t id, struct timespec *ts) {
    if (id == CLOCK_MONOTONIC) {
        /* 単調増加時計：mach_absolute_time をナノ秒へ変換 */
        static mach_timebase_info_data_t tb;
        uint64_t t;
        if (tb.denom == 0) mach_timebase_info(&tb);
        t = mach_absolute_time() * tb.numer / tb.denom;
        ts->tv_sec = t / 1000000000ULL;
        ts->tv_nsec = t % 1000000000ULL;
    } else {
        /* 実時間：gettimeofday で代用 */
        struct timeval tv;
        gettimeofday(&tv, NULL);
        ts->tv_sec = tv.tv_sec;
        ts->tv_nsec = tv.tv_usec * 1000;
    }
    return 0;
}
#endif
#endif
