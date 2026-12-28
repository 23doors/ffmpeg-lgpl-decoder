/*
 * Opens a URL as RMP does and reports how that and the reading went, on one
 * line: open=RESULT ms=N packets=N read=RESULT, RESULT being ok, eof,
 * certificate, store (no list of authorities), exit (interrupted) or
 * FFmpeg's text of the error.
 *
 * usage: tlsread URL [-o key=value]... [-avio] [-interrupt MS] [-twice MS]
 *                [-packets N] [-fail-alloc] [-v]
 *   -avio       no demuxer: read 1000 bytes, seek on 1000000 and read again
 *   -interrupt  the caller cancels this long after the start
 *   -twice      open and close the URL once before, this many ms earlier
 *   -packets    stop after so many (default: read to the end)
 *   -fail-alloc (not on Windows) open the URL again and again, failing
 *               OpenSSL's first allocation, then the second and so on through
 *               a whole open, each in a process of its own as some crash;
 *               prints failed=N accepted=N instead, the allocations failed
 *               and the opens that worked
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef _WIN32
#include <sys/wait.h>
#include <unistd.h>
#endif
#include <openssl/crypto.h>

#include "libavformat/avformat.h"
#include "libavutil/time.h"

static int64_t start, interrupt_after;

static int interrupted(void *opaque)
{
    return interrupt_after && av_gettime_relative() - start > interrupt_after;
}

static const char *result(int ret)
{
    static char text[2][AV_ERROR_MAX_STRING_SIZE];
    static int n;

    if (ret >= 0)
        return "ok";
#ifdef AVERROR_CERTIFICATE_REFUSED
    if (ret == AVERROR_CERTIFICATE_REFUSED)
        return "certificate";
    if (ret == AVERROR_CERTIFICATE_STORE)
        return "store";
#endif
    if (ret == AVERROR_EOF)
        return "eof";
    if (ret == AVERROR_EXIT)
        return "exit";
    n = !n;
    return av_make_error_string(text[n], sizeof(text[n]), ret);
}

static int fail_at, allocations; /* fail_at 0: none fails */

static int allocation_fails(void)
{
    return fail_at && ++allocations == fail_at;
}

static void *failing_malloc(size_t size, const char *file, int line)
{
    return allocation_fails() ? NULL : malloc(size);
}

static void *failing_realloc(void *old, size_t size, const char *file, int line)
{
    return allocation_fails() ? NULL : realloc(old, size);
}

static void failing_free(void *old, const char *file, int line)
{
    free(old);
}

static int opens(const char *url, const AVDictionary *options)
{
    AVDictionary *copy = NULL;
    AVIOContext *io = NULL;
    int ret;

    av_dict_copy(&copy, options, 0);
    ret = avio_open2(&io, url, AVIO_FLAG_READ, NULL, &copy);
    avio_closep(&io);
    av_dict_free(&copy);
    return ret >= 0;
}

static void fail_allocations(const char *url, const AVDictionary *options)
{
#ifndef _WIN32
    int accepted = 0, n = 1;

    av_log_set_level(AV_LOG_QUIET);
    opens(url, options); /* what OpenSSL sets up once */
    for (;; n++) {
        int status = 0;
        pid_t child = fork();

        if (!child) {
            int ok;

            fail_at = n;
            ok = opens(url, options);
            _exit(allocations < n ? 2 : ok);
        }
        if (child < 0 || waitpid(child, &status, 0) < 0 || (WIFEXITED(status) && WEXITSTATUS(status) == 2))
            break;
        accepted += WIFEXITED(status) && WEXITSTATUS(status) == 1;
    }
    printf("failed=%d accepted=%d\n", n - 1, accepted);
#endif
}

int main(int argc, char **argv)
{
    AVDictionary *options = NULL;
    const char *url = NULL;
    int avio = 0, twice = -1, failing = 0, packets = 0, max_packets = 0, ret, read = 0;
    AVIOInterruptCB callback = { interrupted, NULL };
    int64_t opened;

    av_log_set_level(AV_LOG_WARNING);
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-o") && i + 1 < argc)
            av_dict_parse_string(&options, argv[++i], "=", "", 0);
        else if (!strcmp(argv[i], "-avio"))
            avio = 1;
        else if (!strcmp(argv[i], "-fail-alloc"))
            failing = CRYPTO_set_mem_functions(failing_malloc, failing_realloc, failing_free);
        else if (!strcmp(argv[i], "-v"))
            av_log_set_level(AV_LOG_DEBUG);
        else if (!strcmp(argv[i], "-interrupt") && i + 1 < argc)
            interrupt_after = atoi(argv[++i]) * 1000LL;
        else if (!strcmp(argv[i], "-twice") && i + 1 < argc)
            twice = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-packets") && i + 1 < argc)
            max_packets = atoi(argv[++i]);
        else
            url = argv[i];
    }
    if (failing) {
        fail_allocations(url, options);
        av_dict_free(&options);
        return 0;
    }
    if (twice >= 0) {
        opens(url, options);
        av_usleep(twice * 1000);
    }
    start = av_gettime_relative();

    if (avio) {
        AVIOContext *io = NULL;
        unsigned char buf[1000];

        ret = avio_open2(&io, url, AVIO_FLAG_READ, &callback, &options);
        opened = av_gettime_relative() - start;
        if (ret >= 0 && (read = avio_read(io, buf, sizeof(buf))) >= 0) {
            int64_t pos = avio_seek(io, 1000000, SEEK_SET);
            read = pos < 0 ? (int)pos : avio_read(io, buf, sizeof(buf));
        }
        avio_closep(&io);
    } else {
        AVFormatContext *format = avformat_alloc_context();
        AVPacket *packet = av_packet_alloc();

        format->interrupt_callback = callback;
        ret = avformat_open_input(&format, url, NULL, &options);
        opened = av_gettime_relative() - start;
        while (ret >= 0 && (!max_packets || packets < max_packets) && (read = av_read_frame(format, packet)) >= 0) {
            packets++;
            av_packet_unref(packet);
        }
        av_packet_free(&packet);
        avformat_close_input(&format);
    }
    av_dict_free(&options);
    printf("open=%s ms=%d packets=%d read=%s\n", result(ret), (int)(opened / 1000), packets, result(read));
    return 0;
}
