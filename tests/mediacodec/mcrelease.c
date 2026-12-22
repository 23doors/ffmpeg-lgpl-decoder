/* mcrelease: libavcodec's MediaCodec decoder context (mediacodecdec_common.c)
 * and its public release calls (mediacodec.c), compiled for the host as they
 * are, against a fake codec with Android's rules: an output index belongs to
 * the client from the dequeue that returned it to its release or a flush,
 * the lowest free index is handed out next, and a release of an index the
 * client doesn't own, or on a stopped codec, fails (IllegalStateException).
 * Every picture has a time of its own, so the fake sees a release meant for
 * one picture reach another's.
 *
 * A gate stops a thread on its way into a codec call, which is a thread
 * preempted between libavcodec's check and Android taking the call.
 *
 * usage: mcrelease CHECK    prints PASS or FAIL and what happened; exits 1 on FAIL
 */
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "libavutil/frame.h"
#include "libavutil/mem.h"
#include "libavcodec/avcodec.h"
#include "libavcodec/ffjni.h"
#include "libavcodec/mediacodec.h"
#include "libavcodec/mediacodec_surface.h"
#include "libavcodec/mediacodec_wrapper.h"
#include "libavcodec/mediacodecdec_common.h"

#define BUFFERS 4
#define NO_INDEX (-1)
/* how long a thread that ought to get through may take, and how long one
 * that ought to wait is watched */
#define WAIT_MS 1000

enum Point { NOWHERE, IN_RELEASE, IN_FLUSH, IN_DEQUEUE };
enum How { DISCARD, TIMED, FREE };

/* ---- the gate ---- */

static struct {
    pthread_mutex_t lock;
    pthread_cond_t cond;
    enum Point point; /* the next thread to come by here stops */
    int stopped;
} gate = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, NOWHERE, 0 };

static void gate_arm(enum Point point)
{
    pthread_mutex_lock(&gate.lock);
    gate.point   = point;
    gate.stopped = 0;
    pthread_mutex_unlock(&gate.lock);
}

static void gate_pass(enum Point point)
{
    pthread_mutex_lock(&gate.lock);
    if (gate.point == point && !gate.stopped) {
        gate.stopped = 1;
        pthread_cond_broadcast(&gate.cond);
        while (gate.point == point)
            pthread_cond_wait(&gate.cond, &gate.lock);
    }
    pthread_mutex_unlock(&gate.lock);
}

static void gate_wait_stopped(void)
{
    pthread_mutex_lock(&gate.lock);
    while (!gate.stopped)
        pthread_cond_wait(&gate.cond, &gate.lock);
    pthread_mutex_unlock(&gate.lock);
}

static void gate_open(void)
{
    pthread_mutex_lock(&gate.lock);
    gate.point = NOWHERE;
    pthread_cond_broadcast(&gate.cond);
    pthread_mutex_unlock(&gate.lock);
}

/* ---- the fake codec ---- */

static struct {
    FFAMediaCodec codec;
    pthread_mutex_t lock;
    int fail_configure, fail_start, fail_create;
    int running;
    int owned[BUFFERS];       /* by the client */
    int64_t picture[BUFFERS]; /* the time of the picture in each */
    int64_t next_picture;
    int flushes, stops, deletes;
    int rendered, dropped;
    int wrong;                /* releases that reached another picture */
    int illegal;              /* releases Android would have thrown at */
} fake = { .lock = PTHREAD_MUTEX_INITIALIZER };

/* the picture the calling thread means to release, 0 for none */
static _Thread_local int64_t meant;

static int fake_release(size_t index, int render)
{
    int ret = 0;

    gate_pass(IN_RELEASE);
    pthread_mutex_lock(&fake.lock);
    if (!fake.running || !fake.owned[index]) {
        fake.illegal++;
        ret = AVERROR_EXTERNAL;
    } else {
        if (fake.picture[index] != meant)
            fake.wrong++;
        fake.owned[index] = 0;
        if (render)
            fake.rendered++;
        else
            fake.dropped++;
    }
    pthread_mutex_unlock(&fake.lock);
    return ret;
}

static int codec_release(FFAMediaCodec *c, size_t index, int render)
{
    return fake_release(index, render);
}

static int codec_release_at(FFAMediaCodec *c, size_t index, int64_t ns)
{
    return fake_release(index, 1);
}

static int codec_flush(FFAMediaCodec *c)
{
    gate_pass(IN_FLUSH);
    pthread_mutex_lock(&fake.lock);
    memset(fake.owned, 0, sizeof(fake.owned));
    fake.flushes++;
    pthread_mutex_unlock(&fake.lock);
    return 0;
}

static ssize_t codec_dequeue_output(FFAMediaCodec *c, FFAMediaCodecBufferInfo *info, int64_t timeout)
{
    ssize_t index = NO_INDEX;

    gate_pass(IN_DEQUEUE);
    pthread_mutex_lock(&fake.lock);
    for (int i = 0; i < BUFFERS && index < 0; i++)
        if (!fake.owned[i])
            index = i;
    if (index >= 0) {
        fake.owned[index]        = 1;
        fake.picture[index]      = ++fake.next_picture;
        info->size               = 1;
        info->presentationTimeUs = fake.picture[index];
    }
    pthread_mutex_unlock(&fake.lock);
    return index;
}

static int codec_configure(FFAMediaCodec *c, const FFAMediaFormat *format, FFANativeWindow *surface, void *crypto, uint32_t flags)
{
    return fake.fail_configure ? AVERROR_EXTERNAL : 0;
}

static int codec_start(FFAMediaCodec *c)
{
    if (fake.fail_start)
        return AVERROR_EXTERNAL;
    fake.running = 1;
    return 0;
}

static int codec_stop(FFAMediaCodec *c)
{
    pthread_mutex_lock(&fake.lock);
    fake.running = 0;
    fake.stops++;
    pthread_mutex_unlock(&fake.lock);
    return 0;
}

static int codec_delete(FFAMediaCodec *c)
{
    pthread_mutex_lock(&fake.lock);
    fake.running = 0;
    fake.deletes++;
    pthread_mutex_unlock(&fake.lock);
    return 0;
}

static char *format_string(FFAMediaFormat *format) { return av_strdup("fake"); }
static FFAMediaFormat input_format = { .toString = format_string };

static FFAMediaFormat *codec_no_format(FFAMediaCodec *c) { return NULL; }
static int codec_try_again(FFAMediaCodec *c, ssize_t index) { return index == NO_INDEX; }
static int codec_not(FFAMediaCodec *c, ssize_t index) { return 0; }
static int codec_eos_flag(FFAMediaCodec *c) { return 4; }

FFAMediaCodec *ff_AMediaCodec_createCodecByName(const char *name, int ndk)
{
    if (fake.fail_create)
        return NULL;
    memset(fake.owned, 0, sizeof(fake.owned));
    fake.codec = (FFAMediaCodec) {
        .delete                    = codec_delete,
        .configure                 = codec_configure,
        .start                     = codec_start,
        .stop                      = codec_stop,
        .flush                     = codec_flush,
        .dequeueOutputBuffer       = codec_dequeue_output,
        .getOutputFormat           = codec_no_format,
        .releaseOutputBuffer       = codec_release,
        .releaseOutputBufferAtTime = codec_release_at,
        .infoTryAgainLater         = codec_try_again,
        .infoOutputBuffersChanged  = codec_not,
        .infoOutputFormatChanged   = codec_not,
        .getBufferFlagEndOfStream  = codec_eos_flag,
    };
    return &fake.codec;
}

/* ---- the rest of libavcodec and the JVM, as far as these files call them ---- */

FFAMediaCodec *ff_AMediaCodec_createDecoderByType(const char *mime, int ndk) { return NULL; }
int ff_AMediaCodecProfile_getProfileFromAVCodecContext(AVCodecContext *avctx) { return 0; }
char *ff_AMediaCodecList_getCodecNameByType(const char *mime, int profile, int encoder, void *log) { return av_strdup("fake"); }
enum AVColorRange ff_AMediaFormatColorRange_to_AVColorRange(int v) { return AVCOL_RANGE_UNSPECIFIED; }
enum AVColorSpace ff_AMediaFormatColorStandard_to_AVColorSpace(int v) { return AVCOL_SPC_UNSPECIFIED; }
enum AVColorPrimaries ff_AMediaFormatColorStandard_to_AVColorPrimaries(int v) { return AVCOL_PRI_UNSPECIFIED; }
enum AVColorTransferCharacteristic ff_AMediaFormatColorTransfer_to_AVColorTransfer(int v) { return AVCOL_TRC_UNSPECIFIED; }
enum AVPixelFormat ff_get_format(AVCodecContext *avctx, const enum AVPixelFormat *fmt) { return AV_PIX_FMT_MEDIACODEC; }
int ff_get_buffer(AVCodecContext *avctx, AVFrame *frame, int flags) { return AVERROR(ENOSYS); }
int ff_set_dimensions(AVCodecContext *avctx, int width, int height) { return 0; }
int ff_set_sar(AVCodecContext *avctx, AVRational sar) { return 0; }
JNIEnv *ff_jni_get_env(void *log) { return NULL; }

FFANativeWindow *ff_mediacodec_surface_ref(void *surface, void *window, void *log)
{
    return av_mallocz(sizeof(FFANativeWindow));
}

int ff_mediacodec_surface_unref(FFANativeWindow *window, void *log)
{
    av_free(window);
    return 0;
}

/* ---- the decoder and its frames ---- */

static AVMediaCodecContext surface = { .surface = &surface };
static AVCodecContext avctx = {
    .codec_type      = AVMEDIA_TYPE_VIDEO,
    .pix_fmt         = AV_PIX_FMT_MEDIACODEC,
    .hwaccel_context = &surface,
};

/* NULL when the init fails, which frees the context, as in mediacodecdec.c */
static MediaCodecDecContext *open_decoder(int delay_flush)
{
    MediaCodecDecContext *s = av_mallocz(sizeof(*s));

    s->delay_flush = delay_flush;
    return ff_mediacodec_dec_init(&avctx, s, "video/fake", &input_format) < 0 ? NULL : s;
}

/* the next picture, NULL when the client holds every buffer */
static AVFrame *receive(MediaCodecDecContext *s)
{
    AVFrame *frame = av_frame_alloc();

    if (ff_mediacodec_dec_receive(&avctx, s, frame, false) < 0)
        av_frame_free(&frame);
    return frame;
}

/* a player's release of the picture, before it drops the frame */
static void release(AVFrame *frame, enum How how)
{
    AVMediaCodecBuffer *buffer = (AVMediaCodecBuffer *)frame->data[3];

    meant = frame->pts;
    if (how == DISCARD)
        av_mediacodec_release_buffer(buffer, 0);
    else if (how == TIMED)
        av_mediacodec_render_buffer_at_time(buffer, 1);
    meant = 0;
}

static void drop(AVFrame *frame)
{
    meant = frame->pts;
    av_frame_free(&frame);
    meant = 0;
}

static int client_holds(const AVFrame *frame)
{
    int held = 0;

    pthread_mutex_lock(&fake.lock);
    for (int i = 0; i < BUFFERS; i++)
        held |= fake.owned[i] && fake.picture[i] == frame->pts;
    pthread_mutex_unlock(&fake.lock);
    return held;
}

/* ---- threads: one task each, whose end can be watched ---- */

typedef struct Task {
    enum { RELEASE, FLUSH, FLUSH_RECEIVE, RECEIVE, CLOSE } what;
    MediaCodecDecContext *s;
    AVFrame *frame; /* to release and drop, or the one received */
    enum How how;
    pthread_t thread;
    atomic_int done;
} Task;

static void *run_task(void *arg)
{
    Task *t = arg;

    switch (t->what) {
    case RELEASE:
        release(t->frame, t->how);
        drop(t->frame);
        break;
    case FLUSH:
        ff_mediacodec_dec_flush(&avctx, t->s);
        break;
    case FLUSH_RECEIVE:
        ff_mediacodec_dec_flush(&avctx, t->s);
        t->frame = receive(t->s);
        break;
    case RECEIVE:
        t->frame = receive(t->s);
        break;
    case CLOSE:
        ff_mediacodec_dec_close(&avctx, t->s);
        break;
    }
    atomic_store(&t->done, 1);
    return NULL;
}

static void start(Task *t)
{
    atomic_init(&t->done, 0);
    if (pthread_create(&t->thread, NULL, run_task, t))
        abort();
}

/* whether the task ends within WAIT_MS */
static int ends(Task *t)
{
    for (int i = 0; i < WAIT_MS && !atomic_load(&t->done); i++)
        usleep(1000);
    return atomic_load(&t->done);
}

static void join(Task *t) { pthread_join(t->thread, NULL); }

/* ---- the checks ---- */

static const char *check;

static int result(int ok, const char *text, ...)
{
    va_list args;

    printf("%s mc-%s: ", ok ? "PASS" : "FAIL", check);
    va_start(args, text);
    vprintf(text, args);
    va_end(args);
    printf(" [wrong picture %d, IllegalStateException %d, rendered %d, dropped %d, stops %d, deletes %d]\n",
           fake.wrong, fake.illegal, fake.rendered, fake.dropped, fake.stops, fake.deletes);
    return !ok;
}

/* A release of a picture stops on its way into the codec; meanwhile the
 * decode thread flushes and takes the next picture, which gets the index. */
static int check_flush(enum How how)
{
    MediaCodecDecContext *s = open_decoder(0);
    Task presenter = { .what = RELEASE, .how = how, .frame = receive(s) };
    Task decode    = { .what = FLUSH_RECEIVE, .s = s };
    int kept, shown, clean;

    gate_arm(IN_RELEASE);
    start(&presenter);
    gate_wait_stopped();
    start(&decode);
    ends(&decode);
    gate_open();
    join(&presenter);
    join(&decode);

    kept = client_holds(decode.frame);
    clean = !fake.wrong && !fake.illegal;
    shown = fake.rendered;
    release(decode.frame, TIMED);
    shown = fake.rendered - shown;
    drop(decode.frame);
    ff_mediacodec_dec_close(&avctx, s);
    return result(clean && kept && shown == 1 && fake.stops == 1 && fake.deletes == 1,
                  "the picture after a flush %s", kept && shown == 1 ? "is kept and shown" : "was released by the old frame");
}

/* The same against close(): it must not stop the codec under a release. */
static int check_close(enum How how)
{
    MediaCodecDecContext *s = open_decoder(0);
    Task presenter = { .what = RELEASE, .how = how, .frame = receive(s) };
    Task decode    = { .what = CLOSE, .s = s };

    gate_arm(IN_RELEASE);
    start(&presenter);
    gate_wait_stopped();
    start(&decode);
    ends(&decode);
    gate_open();
    join(&presenter);
    join(&decode);
    return result(!fake.illegal && fake.rendered + fake.dropped == 1 && fake.deletes == 1,
                  "a release during close %s", fake.illegal ? "reached a stopped codec" : "gets through before the codec stops");
}

/* Frames of before a flush leave the codec alone after it. */
static int check_stale(void)
{
    MediaCodecDecContext *s = open_decoder(0);
    AVFrame *old[3], *new[3];
    int kept = 1;

    for (int i = 0; i < 3; i++)
        old[i] = receive(s);
    ff_mediacodec_dec_flush(&avctx, s);
    for (int i = 0; i < 3; i++)
        new[i] = receive(s);
    for (int i = 0; i < 3; i++) {
        release(old[i], i);
        drop(old[i]);
        kept &= client_holds(new[i]);
    }
    for (int i = 0; i < 3; i++)
        drop(new[i]);
    ff_mediacodec_dec_close(&avctx, s);
    return result(kept && !fake.wrong && !fake.illegal && fake.dropped == 3 && fake.stops == 1,
                  "releases of frames of before a flush don't reach the codec");
}

/* A log callback that drops another frame of the decoder while a release
 * logs: no lock is held there (setup.sh's strict mutexes abort on one taken
 * twice). */
static AVFrame *drop_in_log;

static void log_drops(void *avcl, int level, const char *fmt, va_list args)
{
    AVFrame *frame = drop_in_log;
    int64_t outer = meant;

    if (level <= AV_LOG_FATAL)
        vfprintf(stderr, fmt, args); /* the strict mutexes' reason to abort */
    if (!frame || !strstr(fmt, "output buffer"))
        return;
    drop_in_log = NULL;
    drop(frame);
    meant = outer;
}

static int check_log(enum How how)
{
    MediaCodecDecContext *s = open_decoder(0);
    AVFrame *a = receive(s);
    int dropped;

    drop_in_log = receive(s);
    av_log_set_callback(log_drops);
    release(a, how);
    drop(a);
    av_log_set_callback(av_log_default_callback);
    dropped = !drop_in_log;
    ff_mediacodec_dec_close(&avctx, s);
    return result(dropped && !fake.wrong && !fake.illegal && fake.rendered + fake.dropped == 2 &&
                  fake.stops == 1 && fake.deletes == 1,
                  "a log callback %s", dropped ? "can drop another frame of the decoder" : "never saw the release");
}

/* While the decode thread is in the codec's flush or a dequeue, a release
 * gets through: no lock is held there. */
static int check_unlocked(enum Point point)
{
    MediaCodecDecContext *s = open_decoder(0);
    Task presenter = { .what = RELEASE, .how = TIMED, .frame = receive(s) };
    Task decode    = { .what = point == IN_FLUSH ? FLUSH : RECEIVE, .s = s };
    int through;

    gate_arm(point);
    start(&decode);
    gate_wait_stopped();
    start(&presenter);
    through = ends(&presenter);
    gate_open();
    join(&presenter);
    join(&decode);
    if (decode.frame)
        drop(decode.frame);
    ff_mediacodec_dec_close(&avctx, s);
    return result(through && !fake.wrong && !fake.illegal, "a release %s the decode thread's codec call",
                  through ? "doesn't wait for" : "waited for");
}

/* A frame already released is dropped without waiting for another's
 * release. */
static int check_released(void)
{
    MediaCodecDecContext *s = open_decoder(0);
    Task slow = { .what = RELEASE, .how = TIMED, .frame = receive(s) };
    Task fast = { .what = RELEASE, .how = FREE };
    int through;

    fast.frame = receive(s);
    release(fast.frame, TIMED);
    gate_arm(IN_RELEASE);
    start(&slow);
    gate_wait_stopped();
    start(&fast);
    through = ends(&fast);
    gate_open();
    join(&slow);
    join(&fast);
    ff_mediacodec_dec_close(&avctx, s);
    return result(through && !fake.wrong && !fake.illegal && fake.rendered == 2 && fake.stops == 1,
                  "the drop of a released frame %s another release", through ? "doesn't wait for" : "waited for");
}

/* Frames that outlive their decoder: the codec runs on until the last. */
static int check_after_close(void)
{
    MediaCodecDecContext *s = open_decoder(0);
    Task last = { .what = RELEASE, .how = FREE };
    AVFrame *shown = receive(s);
    int kept;

    last.frame = receive(s);
    ff_mediacodec_dec_close(&avctx, s);
    kept = !fake.stops && !fake.deletes;
    release(shown, TIMED);
    drop(shown);
    kept &= !fake.deletes;
    start(&last);
    join(&last);
    return result(kept && fake.rendered == 1 && fake.dropped == 1 && !fake.illegal && fake.deletes == 1,
                  "frames held past close are rendered and dropped, the codec goes with the last");
}

/* delay_flush=1: the flush waits for the last frame, as before. */
static int check_delay_flush(void)
{
    MediaCodecDecContext *s = open_decoder(1);
    AVFrame *a = receive(s), *b = receive(s);
    int ok;

    ok = !ff_mediacodec_dec_flush(&avctx, s) && ff_mediacodec_dec_is_flushing(&avctx, s);
    release(a, TIMED);
    drop(a);
    release(b, DISCARD);
    ok &= !ff_mediacodec_dec_flush(&avctx, s) && !fake.flushes;
    drop(b);
    ok &= ff_mediacodec_dec_flush(&avctx, s) == 1 && !ff_mediacodec_dec_is_flushing(&avctx, s) && fake.flushes == 1;
    ff_mediacodec_dec_close(&avctx, s);
    return result(ok && !fake.wrong && !fake.illegal && fake.rendered == 1 && fake.dropped == 1 && fake.stops == 1 && fake.deletes == 1,
                  "delay_flush=1 flushes once the last frame is gone");
}

/* A failed init frees everything (what it did: the sanitizers and strict
 * mutexes of setup.sh's build). */
static int check_init(void)
{
    int ok;

    fake.fail_create = 1;
    ok = !open_decoder(0) && fake.deletes == 0;
    fake.fail_create = 0;
    fake.fail_configure = 1;
    ok &= !open_decoder(0) && fake.deletes == 1;
    fake.fail_configure = 0;
    fake.fail_start = 1;
    ok &= !open_decoder(0) && fake.deletes == 2;
    return result(ok, "a failed create, configure or start frees the codec and the context");
}

/* Presenters releasing at random against a decode thread that flushes at
 * random and closes in the end. */
#define PRESENTERS 3
static struct {
    pthread_mutex_t lock;
    AVFrame *frames[2];
    int stop;
} queue = { PTHREAD_MUTEX_INITIALIZER };

static void *present(void *arg)
{
    unsigned seed = (unsigned)(size_t)arg;

    for (;;) {
        AVFrame *frame = NULL;
        int stop, how = rand_r(&seed) % 3;

        pthread_mutex_lock(&queue.lock);
        for (int i = 0; i < 2 && !frame; i++)
            FFSWAP(AVFrame *, frame, queue.frames[i]);
        stop = queue.stop;
        pthread_mutex_unlock(&queue.lock);
        if (frame) {
            release(frame, how);
            drop(frame);
        } else if (stop) {
            return NULL;
        } else {
            sched_yield();
        }
    }
}

static int check_stress(void)
{
    pthread_t threads[PRESENTERS];
    MediaCodecDecContext *s = open_decoder(0);
    unsigned seed = 1;
    int pictures = 0, flushes = 0;
    time_t end = time(NULL) + 4;

    for (int i = 0; i < PRESENTERS; i++)
        pthread_create(&threads[i], NULL, present, (void *)(size_t)(i + 2));
    while (time(NULL) < end) {
        AVFrame *frame = receive(s);

        if (frame) {
            pictures++;
            pthread_mutex_lock(&queue.lock);
            for (int i = 0; i < 2 && frame; i++)
                if (!queue.frames[i])
                    FFSWAP(AVFrame *, frame, queue.frames[i]);
            pthread_mutex_unlock(&queue.lock);
            if (frame)
                drop(frame);
        }
        if (rand_r(&seed) % 4 == 0) {
            ff_mediacodec_dec_flush(&avctx, s);
            flushes++;
        }
    }
    pthread_mutex_lock(&queue.lock);
    queue.stop = 1;
    pthread_mutex_unlock(&queue.lock);
    /* close against the presenters' last releases */
    ff_mediacodec_dec_close(&avctx, s);
    for (int i = 0; i < PRESENTERS; i++)
        pthread_join(threads[i], NULL);
    return result(!fake.wrong && !fake.illegal && fake.deletes == 1,
                  "%d presenters against %d pictures and %d flushes", PRESENTERS, pictures, flushes);
}

int main(int argc, char **argv)
{
    check = argc > 1 ? argv[1] : "";
    av_log_set_level(AV_LOG_QUIET);
    if (!strcmp(check, "flush-discard"))    return check_flush(DISCARD);
    if (!strcmp(check, "flush-timed"))      return check_flush(TIMED);
    if (!strcmp(check, "flush-free"))       return check_flush(FREE);
    if (!strcmp(check, "close-discard"))    return check_close(DISCARD);
    if (!strcmp(check, "close-timed"))      return check_close(TIMED);
    if (!strcmp(check, "close-free"))       return check_close(FREE);
    if (!strcmp(check, "stale"))            return check_stale();
    if (!strcmp(check, "log-discard"))      return check_log(DISCARD);
    if (!strcmp(check, "log-timed"))        return check_log(TIMED);
    if (!strcmp(check, "log-free"))         return check_log(FREE);
    if (!strcmp(check, "unlocked-flush"))   return check_unlocked(IN_FLUSH);
    if (!strcmp(check, "unlocked-dequeue")) return check_unlocked(IN_DEQUEUE);
    if (!strcmp(check, "released"))         return check_released();
    if (!strcmp(check, "after-close"))      return check_after_close();
    if (!strcmp(check, "delay-flush"))      return check_delay_flush();
    if (!strcmp(check, "init"))             return check_init();
    if (!strcmp(check, "stress"))           return check_stress();
    fprintf(stderr, "usage: mcrelease CHECK\n");
    return 2;
}
