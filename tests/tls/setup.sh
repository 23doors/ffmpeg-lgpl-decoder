#!/bin/sh
# Builds the TLS harness against the pack's FFmpeg: the portfile's REF
# (checked against its SHA512) with the portfile's patch series applied in
# order, as a minimal static host build with OpenSSL, and tlsread. Runs on
# Linux, macOS and Windows (MSYS2's MINGW64 or CLANG64 shell).
#
# usage: tests/tls/setup.sh WORKDIR [LAST_PATCH]
#   LAST_PATCH  apply the series only up to this number (e.g. 0165), to see
#               the checks fail without the later patches
# Needs: curl, git, a C compiler, make, OpenSSL 3 and libxml2 with their
# pkg-config files. Builds with make -j${JOBS:-4}.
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

rm -rf src build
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
     --disable-autodetect --enable-static --disable-shared --enable-openssl --enable-libxml2 \
     --disable-avdevice --disable-avfilter --disable-swscale --disable-swresample \
     --enable-demuxer=hls,dash,aac,webvtt --enable-parser=aac \
     --enable-protocol=http,https,tls,tcp,udp,file,crypto > configure.log
 make -j"${JOBS:-4}" libavformat/libavformat.a libavcodec/libavcodec.a libavutil/libavutil.a > make.log)

# shellcheck disable=SC2046
"${CC:-cc}" -O1 -g -Ibuild -Isrc $(pkg-config --cflags openssl) -o tlsread "$HERE/tlsread.c" \
    build/libavformat/libavformat.a build/libavcodec/libavcodec.a build/libavutil/libavutil.a \
    $(sed -n 's/^EXTRALIBS-av\(format\|codec\|util\)=//p' build/ffbuild/config.mak)
if [ "$(uname)" = Darwin ]; then
    cc -dynamiclib -o slowtrust.dylib "$HERE/slowtrust.c" -framework CoreFoundation -framework Security
fi
echo "harness ready in $W (patches up to $LAST)"
