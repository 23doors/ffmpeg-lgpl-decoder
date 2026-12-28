#!/bin/sh
# The checks of a server's certificate (patches 0166-0168) against a harness
# built by setup.sh: server.py serves the same files with a good certificate
# and with every kind of bad one. Prints PASS or FAIL for each; the exit
# status is the number of failures. With the series only up to 0165
# (setup.sh WORKDIR 0165) everything a bad server sends is read.
#
# The certificates are generated on every run. Their authority is trusted
# through ca_file, and in the sys-* checks through the system: on Linux by
# SSL_CERT_FILE, elsewhere only with SYSTEM_TRUSTS_CA=N, a command line that
# puts "$1" in the system's store (the Windows runner's: a throwaway
# machine). Without it those checks are skipped, and the ones that the system
# refuses the authority still run. SYSTEM=android: the harness of
# android/setup.sh, on its device.
#
# usage: tests/tls/check.sh WORKDIR
set -u
W=$(cd "$1" && pwd)
SYSTEM=${SYSTEM:-$(uname)}
HERE=$(cd "$(dirname "$0")" && pwd)
OUT="$W/out"; mkdir -p "$OUT"
export PORT="${PORT:-19090}"
CERTS="$W/certs"
FAIL=0
if [ "$HERE/tlsread.c" -nt "$(ls "$W"/tlsread "$W"/tlsread.exe 2>/dev/null | head -1)" ]; then
    echo "FAIL harness: older than tlsread.c (run setup.sh $W)"
    exit 1
fi
CAP=$(command -v timeout || command -v gtimeout || true)
cap() { if [ -n "$CAP" ]; then "$CAP" 60 "$@"; else "$@"; fi; }
sh "$HERE/certs.sh" "$CERTS" > "$OUT/certs.log" 2>&1 || { cat "$OUT/certs.log"; exit 1; }
CA="$CERTS/ca.pem"
unset SSL_CERT_FILE SSL_CERT_DIR http_proxy no_proxy
# what RMP asks for: a certificate must not be asked for again by any of them
RMPO="-o reconnect=1 -o reconnect_streamed=1 -o reconnect_on_network_error=1 -o reconnect_on_http_error=5xx,408,429
      -o reconnect_max_retries=3 -o reconnect_delay_max=2 -o rw_timeout=8000000"
HLSO="-o seg_max_retry=0 -o seg_skip=live -o m3u8_hold_counters=10 -o extension_picky=0"

# url KIND [HOST]: the server's address
url() {
    i=0
    for k in http good self expired wrongname named swap cnonly client nointer nointer-hang nointer-expired; do
        [ "$k" = "$1" ] && break
        i=$((i + 1))
    done
    if [ "$1" = http ]; then echo "http://127.0.0.1:$PORT"; else echo "https://${2:-localhost}:$((PORT + i))"; fi
}
# run NAME URL [ARGS]: the result in $OUT/NAME.txt, the log in NAME.log, the
# servers' in NAME.server.log
run() {
    name=$1; shift
    python3 -I "$HERE/server.py" "$CERTS" "$PORT" > "$OUT/$name.server.log" 2>&1 &
    srv=$!
    n=0
    until grep -q listening "$OUT/$name.server.log"; do
        if [ $n -ge 300 ] || ! kill -0 $srv 2>/dev/null; then
            echo "FAIL $name: no server"; cat "$OUT/$name.server.log"; exit 1
        fi
        sleep 0.1; n=$((n + 1))
    done
    # shellcheck disable=SC2086
    cap "$W/tlsread" "$@" $RMPO > "$OUT/$name.txt" 2> "$OUT/$name.log"
    kill $srv; wait $srv 2>/dev/null
}
field() { tr -d '\r' < "$OUT/$1.txt" | tr ' ' '\n' | sed -n "s/^$2=//p"; }
served() { grep -c "^TLS $2 ok" "$OUT/$1.server.log"; }
asked() { grep -c "^TLS $2 " "$OUT/$1.server.log"; }
# TEXT holds no $(command): it would replace the STATUS "$?" given after it
result() { # NAME TEXT STATUS
    if [ "$3" = 0 ]; then echo "PASS $1: $2"; else
        echo "FAIL $1: $2 ($(cat "$OUT/$1.txt" 2>/dev/null))"; FAIL=$((FAIL + 1)); fi
}
plays() { # NAME PACKETS TEXT
    [ "$(field "$1" open)" = ok ] && [ "$(field "$1" read)" = eof ] && [ "$(field "$1" packets)" = "$2" ]
    result "$1" "$3" $?
}
# refused NAME WHERE KIND TEXT: WHERE (open or read) reports the certificate,
# after a single connection to KIND
refused() {
    times=$(asked "$1" "$3")
    [ "$(field "$1" "$2")" = certificate ] && [ "$times" = 1 ]
    result "$1" "$4 (asked $times times)" $?
}

# packets; FFmpeg asks a DASH list for one more segment than its duration has
FILM=5640 HLS=940 DASH=1034
echo "== the server opened"
run good "$(url good)/a.aac" -o ca_file="$CA"; plays good $FILM "a trusted server plays"
run good-ip "$(url good 127.0.0.1)/a.aac" -o ca_file="$CA"; plays good-ip $FILM "one with its address in the certificate plays by address"
run http "$(url http)/a.aac"; plays http $FILM "plain http plays"
for k in self:self-signed expired:expired wrongname:"for another name" cnonly:"with a common name only" client:"for a client" named:"shown to a client without its name"; do
    run "bad-${k%%:*}" "$(url "${k%%:*}")/a.aac" -o ca_file="$CA"
    refused "bad-${k%%:*}" open "${k%%:*}" "a certificate ${k#*:} is refused"
done
run off "$(url self)/a.aac" -o tls_verify=0; plays off $FILM "tls_verify=0 plays"
# (short_seek_size: a device's large receive buffer reads on to the target instead)
run seek "$(url swap)/a.aac" -avio -o ca_file="$CA" -o short_seek_size=1
[ "$(field seek open)" = ok ] && [ "$(field seek read)" = certificate ] && [ "$(asked seek swap)" = 2 ]
result seek "a server whose certificate changed at a seek's new request is refused" $?
run hang "$(url http)/hang" -interrupt 500
[ "$(field hang open)" = exit ] && [ "$(field hang ms)" -lt 1500 ]; result hang "an open is cancelled" $?

echo "== where it leads"
run redirect "$(url good)/to/self/a.aac" -o ca_file="$CA"; refused redirect open self "a redirect to a self-signed server is refused"
run redirect-http "$(url http)/to/self/a.aac" -o ca_file="$CA"; refused redirect-http open self "one from plain http too"
run redirect-good "$(url http)/to/good/a.aac" -o ca_file="$CA"; plays redirect-good $FILM "one to a trusted server plays"
run hls "$(url good)/hls.m3u8?key" $HLSO -o ca_file="$CA"; plays hls $HLS "HLS plays, key included"
for k in seg key; do
    for live in "" "&live"; do
        run "hls-$k${live#&}" "$(url good)/hls.m3u8?$k=self$live" $HLSO -o ca_file="$CA"
        refused "hls-$k${live#&}" open self "HLS${live:+ (live)} with its $k on a self-signed server is refused"
    done
done
for live in "" "&live"; do
    run "hls-swap${live#&}" "$(url good)/hls.m3u8?seg=swap$live" $HLSO -o ca_file="$CA" -o http_persistent=0 -o http_multiple=0
    [ "$(field "hls-swap${live#&}" read)" = certificate ] && [ "$(asked "hls-swap${live#&}" swap)" = 2 ]
    result "hls-swap${live#&}" "HLS${live:+ (live)} whose segments' certificate changed ends with it" $?
    # the next segment's early open is refused: not asked again when it is due
    run "hls-early${live#&}" "$(url good)/hls.m3u8?seg=swap$live" $HLSO -o ca_file="$CA" -o http_persistent=0 -o http_multiple=1
    [ "$(field "hls-early${live#&}" read)" = certificate ] && [ "$(asked "hls-early${live#&}" swap)" = 2 ]
    result "hls-early${live#&}" "so does one that opens segments early" $?
done
run hls-audio "$(url good)/master.m3u8?audio=self" $HLSO -o ca_file="$CA"; refused hls-audio open self "an audio rendition on a self-signed server is refused"
run hls-audio-seg "$(url good)/master.m3u8?audioseg=self" $HLSO -o ca_file="$CA"; refused hls-audio-seg open self "one whose segments are there"
run hls-variants "$(url good)/master.m3u8?variant=self" $HLSO -o ca_file="$CA"; refused hls-variants open self "a master whose variants are there"
run hls-sub "$(url good)/master.m3u8?sub=self" $HLSO -o ca_file="$CA"; plays hls-sub $((2 * HLS)) "a subtitle rendition on one costs only the subtitles"
[ "$(served hls-sub self)" -le 1 ]; result hls-sub-once "and is not asked for again" $?
run dash "$(url good)/dash.mpd" -o ca_file="$CA"; plays dash $DASH "DASH plays"
run dash-seg "$(url good)/dash.mpd?seg=self" -o ca_file="$CA"
[ "$(field dash-seg open)" = certificate ] || [ "$(field dash-seg read)" = certificate ]; result dash-seg "DASH with its segments on a self-signed server is refused" $?

echo "== a server opened by its address, its name in verifyhost"
N="$(url named 127.0.0.1)"
run name "$N/a.aac" -o ca_file="$CA" -o verifyhost=media.test; plays name $FILM "plays"
grep -q 'sni=media.test' "$OUT/name.server.log"; result name-sni "the server is told the name" $?
run name-hls "$N/hls.m3u8?key" $HLSO -o ca_file="$CA" -o verifyhost=media.test -o http_persistent=0; plays name-hls $HLS "HLS plays on new connections, key included"
run name-dash "$N/dash.mpd" -o ca_file="$CA" -o verifyhost=media.test; plays name-dash $DASH "DASH plays"
run name-wrong "$N/a.aac" -o ca_file="$CA" -o verifyhost=other.test; refused name-wrong open named "refused for another name"
run name-missing "$N/a.aac" -o ca_file="$CA"; refused name-missing open named "refused without the name"
run name-to-good "$N/to/good/a.aac" -o ca_file="$CA" -o verifyhost=media.test; plays name-to-good $FILM "a redirect to another server is checked for that one's name"
run name-to-named "$(url wrongname)/to/named/a.aac" -o ca_file="$CA" -o verifyhost=other.test; refused name-to-named open named "the name is not used for another server"
run name-seg "$N/hls.m3u8?seg=wrongname" $HLSO -o ca_file="$CA" -o verifyhost=media.test; refused name-seg open wrongname "nor for a playlist's"

# the app's local server, which leads to such a server
AT="-o verifyhost=media.test -o verifyhost_origin=$N"
run name-at "$(url http)/at/named/a.aac" -o ca_file="$CA" $AT; plays name-at $FILM "a redirect to its address plays with its origin named"
run name-at-hls "$(url http)/at/named/hls.m3u8?key" $HLSO -o ca_file="$CA" $AT -o http_persistent=0; plays name-at-hls $HLS "HLS too"
run name-at-missing "$(url http)/at/named/a.aac" -o ca_file="$CA" -o verifyhost=media.test; refused name-at-missing open named "and is refused without the origin"

echo "== the system's trust"
# (on Linux a list without the authority: the machine may have none)
[ "$SYSTEM" = Linux ] && export SSL_CERT_FILE="$CERTS/client.crt"
run sys-self "$(url self)/a.aac"; refused sys-self open self "a self-signed certificate is refused with no option given"
run sys-unknown "$(url good)/a.aac"; refused sys-unknown open good "one by an authority the system does not know too"
if [ "$SYSTEM" = Linux ]; then
    export SSL_CERT_FILE=/dev/null
    run sys-none "$(url good)/a.aac"; [ "$(field sys-none open)" = store ]
    result sys-none "a system without a list has an error of its own" $?
fi
TRUSTED=1
case $SYSTEM in
Linux) export SSL_CERT_FILE="$CA";;
*) if [ -n "${SYSTEM_TRUSTS_CA:-}" ]; then sh -c "$SYSTEM_TRUSTS_CA" sh "$CA" > "$OUT/trust.log" 2>&1 || { cat "$OUT/trust.log"; FAIL=$((FAIL + 1)); }
   else TRUSTED=; fi;;
esac
if [ -n "$TRUSTED" ]; then
    run sys-good "$(url good)/a.aac"; plays sys-good $FILM "one it knows plays"
    run sys-ip "$(url good 127.0.0.1)/a.aac"; plays sys-ip $FILM "by address too"
    run sys-name "$N/a.aac" -o verifyhost=media.test; plays sys-name $FILM "and by address with the name in verifyhost"
    for k in expired wrongname cnonly client; do
        run "sys-$k" "$(url $k)/a.aac"; refused "sys-$k" open $k "but not a certificate of kind $k"
    done
    run sys-hls "$(url good)/hls.m3u8?seg=wrongname" $HLSO; refused sys-hls open wrongname "nor one of a playlist's server"
    if [ "$SYSTEM" != Linux ] && [ "$SYSTEM" != Darwin ]; then
        run sys-nointer "$(url nointer)/a.aac"; plays sys-nointer $FILM "a server that does not send the intermediate plays"
        [ "$(grep -c "GET http /inter.der" "$OUT/sys-nointer.server.log")" -ge 1 ]; result sys-nointer-asked "which was fetched" $?
        run sys-nointer-expired "$(url nointer-expired)/a.aac"; refused sys-nointer-expired open nointer-expired "but not with an expired certificate"
        if [ "$SYSTEM" = android ]; then
            ! grep -q "GET http /" "$OUT/sys-nointer-expired.server.log"
            result sys-nointer-expired-asked "for which no intermediate is fetched" $?
        fi
    fi
else
    echo "SKIP sys-good and the others with an authority the system trusts"
fi
if [ "$SYSTEM" = Linux ]; then
    # a pipe with one writer: a second read of the list would wait for ever
    rm -f "$OUT/list"; mkfifo "$OUT/list"; cat "$CA" > "$OUT/list" &
    export SSL_CERT_FILE="$OUT/list"
    run sys-once "$(url good)/hls.m3u8" $HLSO -o http_persistent=0; [ "$(asked sys-once good)" -gt 5 ] && plays sys-once $HLS "the list is read once for all connections"
    export SSL_CERT_FILE="$CA"
    run sys-memory "$(url wrongname)/a.aac" -fail-alloc
    [ "$(field sys-memory failed)" -gt 500 ] && [ "$(field sys-memory accepted)" = 0 ]
    result sys-memory "no allocation that fails in OpenSSL lets another name through" $?
    unset SSL_CERT_FILE
else
    # the system fetches the missing intermediate from a server that never
    # answers; macOS does not from this one (slowtrust.c, which its own
    # timeout would not pass on)
    [ "$SYSTEM" = Darwin ] && CAP= && export DYLD_INSERT_LIBRARIES="$W/slowtrust.dylib"
    if [ "$SYSTEM" = Darwin ]; then
        export TRUST_LOG="$OUT/trust-asked"
        # counted NAME TIMES TEXT: how often the system was asked in the last run
        counted() {
            times=$(grep -c . "$TRUST_LOG"); rm -f "$TRUST_LOG"
            [ "$times" = "$2" ] && [ "$(asked "$1" "$4")" -ge 2 ]
            result "$1" "$3 (asked $times times)" $?
        }
        rm -f "$TRUST_LOG"
        run sys-once "$(url good)/hls.m3u8" $HLSO -o http_persistent=0; plays sys-once $HLS "HLS on many connections plays"
        counted sys-once 1 "with the system asked once" good
        run sys-again "$(url good)/a.aac" -twice 3000; counted sys-again 1 "nor again by the next open" good
        run sys-changed "$(url swap)/a.aac" -avio -o short_seek_size=1; counted sys-changed 2 "but about another certificate" swap
        run sys-other "$(url good 127.0.0.1)/to/good/a.aac"; counted sys-other 2 "and about another name" good
        export TRUST_REAL=1
        run sys-refused "$(url good)/a.aac" -twice 0; counted sys-refused 2 "and after a refusal" good
        unset TRUST_REAL
        # good's certificate again, ending between the two opens
        (cd "$CERTS" && openssl ca -batch -notext -config ca.cnf -cert ca.pem -keyfile ca.key -startdate 20200101000000Z \
            -enddate "$(python3 -c 'import time; print(time.strftime("%Y%m%d%H%M%SZ", time.gmtime(time.time() + 3)))')" \
            -extfile good.ext -in good.csr -out good.crt && cat good.crt good.key > good.pem) > "$OUT/certs-soon.log" 2>&1
        run sys-ended "$(url good)/a.aac" -twice 3000 -avio -o short_seek_size=1; counted sys-ended 3 "and once it has expired" good
        unset TRUST_LOG
    fi
    run sys-cancel "$(url nointer-hang)/a.aac" -interrupt 700
    case $(field sys-cancel open) in exit) [ "$(field sys-cancel ms)" -lt 1700 ];; *) false;; esac
    result sys-cancel "an open is cancelled while the system's check waits for the network" $?
    run sys-timeout "$(url nointer-hang)/a.aac"
    least=9000; [ "$SYSTEM" = android ] && least=4000 # RMP's own fetch has 5 s
    [ "$(field sys-timeout open)" = certificate ] && [ "$(field sys-timeout ms)" -ge $least ] && [ "$(field sys-timeout ms)" -lt 16000 ]
    result sys-timeout "which has a limit, without another try" $?
    unset DYLD_INSERT_LIBRARIES
fi
echo "$FAIL failed"
exit $FAIL
