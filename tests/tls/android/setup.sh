#!/bin/sh
# Builds the TLS harness for an arm64 Android device from the sources
# ../setup.sh left in WORKDIR/src, and puts it on the device
# (/data/local/tmp/vuko-tls, nothing else there is touched). Then
#   SYSTEM=android ../check.sh WORKDIR/android
# runs the checks there: WORKDIR/android/tlsread runs the harness through adb.
#
# usage: tests/tls/android/setup.sh WORKDIR SERIAL PACK
#   PACK  an extracted arm64-android-dynamic pack, for its OpenSSL and libxml2
# Needs: the Android SDK (ANDROID_HOME) with an NDK, build-tools and a platform,
# javac, adb.
set -eu
W=$(cd "$1" && pwd) SERIAL=$2 PACK=$(cd "$3" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
SDK=${ANDROID_HOME:-$HOME/Library/Android/sdk}
last() { ls -d "$@" | sort -V | tail -1; }
NDK=$(last "$SDK"/ndk/28*)
BIN=$(last "$NDK"/toolchains/llvm/prebuilt/*)/bin
DEVICE=/data/local/tmp/vuko-tls
A="$W/android"
mkdir -p "$A/build"

cd "$A/build"
export PKG_CONFIG_LIBDIR="$PACK/lib/pkgconfig"
../../src/configure --enable-cross-compile --target-os=android --arch=aarch64 \
    --cc="$BIN/aarch64-linux-android26-clang" --ar="$BIN/llvm-ar" --nm="$BIN/llvm-nm" \
    --ranlib="$BIN/llvm-ranlib" --strip="$BIN/llvm-strip" --pkg-config=pkg-config \
    --disable-everything --disable-programs --disable-doc --disable-autodetect \
    --enable-static --disable-shared --enable-pic --enable-openssl --enable-libxml2 --enable-jni \
    --disable-avdevice --disable-avfilter --disable-swscale --disable-swresample \
    --enable-demuxer=hls,dash,aac,webvtt --enable-parser=aac \
    --enable-protocol=http,https,tls,tcp,udp,file,crypto \
    --extra-cflags="-I$PACK/include" --extra-ldflags="-L$PACK/lib" > configure.log
make -j"${JOBS:-4}" libavformat/libavformat.a libavcodec/libavcodec.a libavutil/libavutil.a > make.log 2>&1
cd "$A"
# shellcheck disable=SC2046
"$BIN/aarch64-linux-android26-clang" -shared -fPIC -O1 -g -Ibuild -I../src -I"$PACK/include" -o libtlsread.so \
    -Dmain=tlsread_main "$HERE/../tlsread.c" "$HERE/jni.c" \
    build/libavformat/libavformat.a build/libavcodec/libavcodec.a build/libavutil/libavutil.a \
    -L"$PACK/lib" $(sed -n 's/^EXTRALIBS-av\(format\|codec\|util\)=//p' build/ffbuild/config.mak) \
    -Wl,-Bsymbolic -Wl,--allow-shlib-undefined
javac --release 8 -d classes "$HERE/TlsRead.java" 2> javac.log || { cat javac.log; exit 1; }
"$(last "$SDK"/build-tools/*)/d8" --min-api 26 --output . classes/TlsRead.class
adb -s "$SERIAL" shell mkdir -p $DEVICE
adb -s "$SERIAL" push libtlsread.so classes.dex "$PACK"/lib/libssl.so "$PACK"/lib/libcrypto.so \
    "$PACK"/lib/libxml2.so "$PACK"/lib/libz.so $DEVICE/ > push.log

# The certificates are new on every run, and so is what check.sh may ask.
cat > tlsread <<EOF
#!/bin/sh
for a; do case \$a in ca_file=*) adb -s $SERIAL push "\${a#ca_file=}" $DEVICE/ca.pem > /dev/null
    set -- "\$@" "ca_file=$DEVICE/ca.pem";; *) set -- "\$@" "\$a";; esac; shift; done
for a; do line="\${line:-} '\$a'"; done
exec adb -s $SERIAL shell "cd $DEVICE && TLSREAD_HOME=$DEVICE LD_LIBRARY_PATH=$DEVICE CLASSPATH=$DEVICE/classes.dex app_process $DEVICE TlsRead\$line"
EOF
chmod +x tlsread
echo "harness ready in $A and on $SERIAL"
