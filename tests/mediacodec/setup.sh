#!/bin/sh
# Builds the MediaCodec release harness against the pack's FFmpeg: the
# portfile's REF (checked against its SHA512) with the portfile's patch
# series applied in order, a static host libavutil, and mcrelease, which is
# libavcodec's mediacodec.c and mediacodecdec_common.c compiled for the host
# against a fake codec (no Android SDK or device). Three builds: plain, with
# AddressSanitizer and with ThreadSanitizer, all with FFmpeg's strict mutexes
# (ASSERT_LEVEL 2: a lock taken twice, or destroyed while held, aborts).
#
# usage: tests/mediacodec/setup.sh WORKDIR [LAST_PATCH]
#   LAST_PATCH  apply the series only up to this number (e.g. 0164), to see
#               the checks fail without the later patches
# Needs: curl, git, a C compiler with the sanitizers, make. Builds with
# make -j${JOBS:-4}.
set -eu
W=$(mkdir -p "$1" && cd "$1" && pwd)
LAST=${2:-9999}
HERE=$(cd "$(dirname "$0")" && pwd)
PORT_DIR="$HERE/../../overlay-ports/ffmpeg"
SHA=$(sed -n 's/^ *SHA512 \([0-9a-f]*\)$/\1/p' "$PORT_DIR/portfile.cmake" | head -1)
REF=$(sed -n 's/^ *REF "*\([^" ]*\)"*$/\1/p' "$PORT_DIR/portfile.cmake" | head -1)
VERSION=$(sed -n 's/.*"version": "\([0-9.]*\)".*/\1/p' "$PORT_DIR/vcpkg.json" | head -1)
[ "$REF" = 'n${VERSION}' ] && REF=n$VERSION

cd "$W"
if [ ! -f "$REF.tar.gz" ]; then
    curl -fsSL -o "$REF.tar.gz.part" "https://github.com/FFmpeg/FFmpeg/archive/$REF.tar.gz"
    mv "$REF.tar.gz.part" "$REF.tar.gz"
fi
echo "$SHA  $REF.tar.gz" | shasum -a 512 -c -

rm -rf src build host
tar xzf "$REF.tar.gz"
mv "FFmpeg-$REF" src
(cd src
 for p in $(sed -n '/PATCHES/,/^)/p' "$PORT_DIR/portfile.cmake" | grep -o '[0-9][0-9][0-9][0-9]-[^ ]*\.patch'); do
     n=${p%%-*}
     [ "$n" -le "$LAST" ] || break
     git apply --ignore-whitespace --whitespace=nowarn "$PORT_DIR/$p"
 done)

mkdir build
(cd build
 ../src/configure --disable-everything --disable-programs --disable-doc \
     --disable-autodetect --enable-static --disable-shared --assert-level=2 \
     --disable-avdevice --disable-avformat --disable-avfilter --disable-swscale --disable-swresample > configure.log
 make -j"${JOBS:-4}" libavutil/libavutil.a > make.log)

# the host's config.h with MediaCodec on: mediacodec.c is a stub without it
mkdir host
sed 's/^#define CONFIG_MEDIACODEC 0$/#define CONFIG_MEDIACODEC 1/' build/config.h > host/config.h
grep -q '^#define CONFIG_MEDIACODEC 1$' host/config.h

EXTRA=
[ "$(uname)" = Darwin ] && EXTRA="-framework CoreFoundation"
# libavutil's buffer.c again, so that ThreadSanitizer sees the frames'
# reference counts
for v in mcrelease: mcrelease-asan:-fsanitize=address mcrelease-tsan:-fsanitize=thread; do
    cc -std=gnu17 -O1 -g ${v#*:} -DHAVE_AV_CONFIG_H -D_GNU_SOURCE -Ihost -I"$HERE/host" -Ibuild -Isrc \
        -o "${v%%:*}" "$HERE/mcrelease.c" src/libavcodec/mediacodec.c src/libavcodec/mediacodecdec_common.c \
        src/libavcodec/mediacodec_sw_buffer.c src/libavutil/buffer.c build/libavutil/libavutil.a \
        -lm -lpthread $EXTRA
done
echo "harness ready in $W (patches up to $LAST)"
