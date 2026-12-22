#!/bin/sh
# The checks of patch 0165 against a harness built by setup.sh: a release of
# a MediaCodec output buffer stopped on its way into the codec while the
# decode thread flushes (the next picture gets the index) or closes. Each
# check prints PASS or FAIL per build (plain, asan, tsan); the exit status is
# the number of failures. With the series only up to 0164 (setup.sh WORKDIR
# 0164) the flush-* checks fail (the old frame's release took the next
# picture's buffer), the close-* ones (the release reached a stopped codec)
# and stress; the others hold what the series did before: a frame of before
# a flush leaves the codec alone, no lock is held in the codec's flush, a
# dequeue or a release's debug log (whose callback may drop another frame),
# frames outlive their decoder, delay_flush=1, a failed init.
#
# usage: tests/mediacodec/check.sh WORKDIR [CHECK...]
set -u
W=$(cd "$1" && pwd); shift
HERE=$(cd "$(dirname "$0")" && pwd)
if [ "$HERE/mcrelease.c" -nt "$W/mcrelease" ]; then
    echo "FAIL harness: $W/mcrelease is older than $HERE/mcrelease.c (run setup.sh $W)"
    exit 1
fi
CAP=$(command -v timeout || command -v gtimeout || true)
FAIL=0
CHECKS=${*:-flush-discard flush-timed flush-free close-discard close-timed close-free stale log-discard log-timed log-free unlocked-flush unlocked-dequeue released after-close delay-flush init stress}
for build in mcrelease mcrelease-asan mcrelease-tsan; do
    echo "$build:"
    for c in $CHECKS; do
        ${CAP:+"$CAP" 60} "$W/$build" "$c" 2> "$W/$build.$c.err"
        status=$?
        if [ $status != 0 ]; then
            FAIL=$((FAIL + 1))
            [ $status = 1 ] || { echo "FAIL mc-$c: exit $status"; head -20 "$W/$build.$c.err"; }
        fi
    done
done
exit $FAIL
