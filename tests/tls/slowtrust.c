/*
 * macOS only, for check.sh's sys-cancel and sys-timeout: loaded into tlsread
 * (DYLD_INSERT_LIBRARIES), it makes the system's check of a certificate take
 * 60 s, as one does that waits for the network (macOS fetches nothing from
 * the test's own server).
 */
#include <Security/Security.h>
#include <unistd.h>

static bool slow_evaluate(SecTrustRef trust, CFErrorRef *error)
{
    sleep(60);
    return SecTrustEvaluateWithError(trust, error);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void *replacement, *replaced;
} interpose = { slow_evaluate, SecTrustEvaluateWithError };
