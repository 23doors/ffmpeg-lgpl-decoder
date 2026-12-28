/*
 * macOS only, loaded into tlsread (DYLD_INSERT_LIBRARIES) by check.sh. For
 * sys-cancel and sys-timeout it makes the system's check of a certificate
 * take 60 s, as one does that waits for the network (macOS fetches nothing
 * from the test's own server). With TRUST_LOG set it adds a line to
 * that file instead, for the checks that count them, and accepts every chain;
 * with TRUST_REAL set as well the system decides.
 */
#include <Security/Security.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static bool slow_evaluate(SecTrustRef trust, CFErrorRef *error)
{
    const char *path = getenv("TRUST_LOG");
    FILE *log = path ? fopen(path, "a") : NULL;

    if (log) {
        fputs("asked\n", log);
        fclose(log);
        return getenv("TRUST_REAL") ? SecTrustEvaluateWithError(trust, error) : true;
    }
    sleep(60);
    return SecTrustEvaluateWithError(trust, error);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void *replacement, *replaced;
} interpose = { slow_evaluate, SecTrustEvaluateWithError };
