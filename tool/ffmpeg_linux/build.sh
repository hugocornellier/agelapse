#!/usr/bin/env bash
# Builds the FFmpeg that AgeLapse ships on Linux: one program without any
# library of the system (not even the C library), so the same file runs on every
# distribution, old or new. The Flatpak leaves it out and has its own FFmpeg.
#
#   tool/ffmpeg_linux/build.sh <output file>
#
# Next to the output it writes THIRD-PARTY-LICENSES.txt.
#
# Needs a C and C++ compiler, cmake, ninja, nasm (on x86), make, git, curl, xz,
# pkg-config and the static C library. build-ffmpeg-linux.yml has the package
# list. WORK sets the build folder.
#
# The parts are those of the FFmpeg bundled on Windows
# (.github/workflows/build-ffmpeg-windows.yml), plus:
#  - setparams, which the app uses with an FFmpeg that it does not ship
#  - FriBidi, for Arabic and Hebrew in date stamps, which the FFmpeg of Linux
#    systems has too
#  - what raw_decoder.dart needs to open RAW photos: the TIFF and JPEG decoders
#    (DNG and most other RAW files are TIFF files) and writing PNG and TIFF.
#    Some phones give a JPEG the name .dng: image_jpeg_pipe is what notices.
set -euo pipefail

OUTPUT=$(realpath -m "${1:?usage: build.sh <output file>}")
WORK=${WORK:-$(mktemp -d)}
DEPS="$WORK/deps"
JOBS=$(nproc)
mkdir -p "$WORK" "$DEPS"
cd "$WORK"

export PKG_CONFIG_LIBDIR="$DEPS/lib/pkgconfig" PKG_CONFIG_PATH=
export CFLAGS="-O3 -fPIC" CXXFLAGS="-O3 -fPIC"

# archive <folder> <sha256> <url>...: the first address that gives the file
# with this hash.
archive() {
  local dir=$1 sha=$2 url; shift 2
  for url in "$@"; do
    if curl -fsSL --retry 5 --retry-all-errors -o "$dir.tar" "$url" &&
      echo "$sha  $dir.tar" | sha256sum -c --quiet -; then
      mkdir -p "$dir"
      tar xf "$dir.tar" -C "$dir" --strip-components=1
      return
    fi
    echo "Could not get $dir from $url" >&2
  done
  return 1
}

# commit <folder> <commit> <repository>...: git checks the content itself.
commit() {
  local dir=$1 sha=$2 url; shift 2
  git init -q "$dir"
  for url in "$@"; do
    for delay in 0 10 30; do
      sleep "$delay"
      if git -C "$dir" fetch -q --depth 1 "$url" "$sha"; then
        git -C "$dir" checkout -q "$sha"
        return
      fi
    done
    echo "Could not get $dir from $url" >&2
  done
  return 1
}

archive zlib bb329a0a2cd0274d05519d61c667c062e06990d72e125ee2dfa8de64f0119d16 \
  https://github.com/madler/zlib/releases/download/v1.3.2/zlib-1.3.2.tar.gz \
  https://zlib.net/fossils/zlib-1.3.2.tar.gz
archive freetype 93cd47eb719c325107f2d3cf087d06299e944c3b48a40b55537302304dea1dd5 \
  https://download.savannah.gnu.org/releases/freetype/freetype-2.15.0.tar.xz \
  https://downloads.sourceforge.net/project/freetype/freetype2/2.15.0/freetype-2.15.0.tar.xz
archive harfbuzz e2ec49090744383cdbe7df808c1cedaafba06a97be8dc4211fe546ba585f12cb \
  https://github.com/harfbuzz/harfbuzz/releases/download/15.2.0/harfbuzz-15.2.0.tar.xz
archive fribidi 1de5e8073d035388b71d0b2d452b1da1f8caeea8a7702997b401fe1b6250727f \
  https://github.com/fribidi/fribidi/releases/download/v1.0.18/fribidi-1.0.18.tar.xz
archive x265 40b1ea0453e0309f0eba934e0ddf533f8f6295966679e8894e8f1c1c8d5e1210 \
  https://bitbucket.org/multicoreware/x265_git/downloads/x265_4.2.tar.gz \
  https://download.videolan.org/pub/videolan/x265/x265_4.2.tar.gz
archive ffmpeg 1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433 \
  https://www.ffmpeg.org/releases/ffmpeg-9.1.tar.xz \
  https://sources.buildroot.net/ffmpeg/ffmpeg-9.1.tar.xz
commit x264 b35605ace3ddf7c1a5d67a2eb553f034aef41d55 \
  https://code.videolan.org/videolan/x264.git \
  https://github.com/mirror/x264.git
commit libvpx 6df3ec34557879fff673706f4a1d9fbd0f3a6f0e \
  https://github.com/webmproject/libvpx.git \
  https://chromium.googlesource.com/webm/libvpx

echo "== zlib"
(cd zlib && ./configure --static --prefix="$DEPS" && make -j"$JOBS" install)

echo "== freetype"
(cd freetype && ./configure --prefix="$DEPS" --enable-static --disable-shared \
  --with-zlib=no --with-bzip2=no --with-png=no --with-harfbuzz=no \
  --with-brotli=no && make -j"$JOBS" && make install)

echo "== harfbuzz"
cmake -S harfbuzz -B harfbuzz/build -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$DEPS" -DCMAKE_INSTALL_LIBDIR=lib \
  -DCMAKE_PREFIX_PATH="$DEPS" -DBUILD_SHARED_LIBS=OFF \
  -DHB_HAVE_FREETYPE=ON -DHB_HAVE_GLIB=OFF -DHB_HAVE_GOBJECT=OFF \
  -DHB_HAVE_ICU=OFF -DHB_HAVE_CAIRO=OFF -DHB_BUILD_SUBSET=OFF \
  -DHB_BUILD_RASTER=OFF -DHB_BUILD_VECTOR=OFF -DHB_BUILD_GPU=OFF
cmake --build harfbuzz/build --target install

echo "== fribidi"
(cd fribidi && ./configure --prefix="$DEPS" --enable-static --disable-shared &&
  make -j"$JOBS" SUBDIRS="gen.tab lib" install)

echo "== x264"
(cd x264 && ./configure --prefix="$DEPS" --enable-static --enable-pic \
  --disable-cli && make -j"$JOBS" install)

# One library for 8, 10 and 12-bit video, put together the way
# build/linux/multilib.sh in its sources does. The app makes no 12-bit video,
# but FFmpeg asks x265 for it, and x265 opens the system's libx265.so for a
# depth it lacks. That kills a static program. x265 ignores LINKED_10BIT and
# LINKED_12BIT unless EXTRA_LIB is set.
echo "== x265"
x265() {
  local dir=$1; shift
  cmake -S x265/source -B "x265/$dir" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_INSTALL_PREFIX="$DEPS" \
    -DLIB_INSTALL_DIR=lib -DENABLE_PIC=ON \
    -DENABLE_SHARED=OFF -DENABLE_CLI=OFF -DENABLE_LIBNUMA=OFF "$@"
  cmake --build "x265/$dir"
}
x265 10bit -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF
x265 12bit -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF -DMAIN12=ON
x265 8bit -DLINKED_10BIT=ON -DLINKED_12BIT=ON \
  "-DEXTRA_LIB=$WORK/x265/10bit/libx265.a;$WORK/x265/12bit/libx265.a"
cmake --install x265/8bit
printf '%s\n' "CREATE $DEPS/lib/libx265.a" 'ADDLIB x265/8bit/libx265.a' \
  'ADDLIB x265/10bit/libx265.a' 'ADDLIB x265/12bit/libx265.a' SAVE END | ar -M
# Its pkg-config file names gcc's shared library, which a static program cannot
# use. The compiler adds the static one itself.
sed -i 's/ -lgcc_s\b//g' "$DEPS/lib/pkgconfig/x265.pc"

echo "== libvpx"
mkdir -p libvpx/build
(cd libvpx/build && ../configure --prefix="$DEPS" --enable-pic \
  --enable-runtime-cpu-detect --enable-vp9-highbitdepth --disable-vp8 \
  --disable-examples --disable-tools --disable-docs --disable-unit-tests &&
  make -j"$JOBS" install)

echo "== ffmpeg"
CONFIGURE=(
  --enable-gpl
  --enable-zlib --enable-libx264 --enable-libx265 --enable-libvpx
  --enable-libfreetype --enable-libharfbuzz --enable-libfribidi
  --disable-everything --disable-doc --disable-ffplay --disable-ffprobe
  --disable-network --disable-autodetect --disable-debug
  --enable-encoder=libx264,libx265,libvpx_vp9,png,tiff
  --enable-decoder=png,wrapped_avframe,tiff,mjpeg
  --enable-muxer=mp4,webm,image2
  --enable-demuxer=concat,image2,image_png_pipe,image_tiff_pipe,image_jpeg_pipe
  --enable-filter=split,format,scale,crop,gblur,overlay,colorchannelmixer
  --enable-filter=color,lutrgb,drawtext,sendcmd,setparams
  --enable-protocol=file
  --enable-indev=lavfi
  --pkg-config-flags=--static
  --extra-cflags="-I$DEPS/include"
  --extra-ldflags="-static -L$DEPS/lib"
  --extra-libs="-lstdc++ -lm -lpthread"
)
(cd ffmpeg && ./configure "${CONFIGURE[@]}" ${FFMPEG_EXTRA_CONFIGURE:-} ||
  { tail -40 ffbuild/config.log; exit 1; })
make -C ffmpeg -j"$JOBS" ffmpeg

mkdir -p "$(dirname "$OUTPUT")"
install -m755 ffmpeg/ffmpeg "$OUTPUT"

# FFmpeg, x264 and x265 are under the GNU General Public License. These parts
# have licences of their own, which go with the program.
{
  for part in 'FreeType: freetype/docs/FTL.TXT' 'HarfBuzz: harfbuzz/COPYING' \
    'FriBidi: fribidi/COPYING' 'libvpx: libvpx/LICENSE' \
    'libvpx patents: libvpx/PATENTS' 'zlib: zlib/LICENSE'; do
    printf '===== %s =====\n\n' "${part%%: *}"
    cat "${part#*: }"
    echo
  done
  printf '===== GNU C Library =====\n\n'
  echo 'The GNU C Library is under the GNU Lesser General Public License 2.1'
  echo 'or later, the text of which is under FriBidi above. This is the one of'
  if ! dpkg-query -W -f 'the package ${source:Package} ${source:Version}\n' \
    libc6-dev 2>/dev/null; then echo 'the system the program was built on'; fi
  sed -n 's/^PRETTY_NAME=//p' /etc/os-release
} > "$(dirname "$OUTPUT")/THIRD-PARTY-LICENSES.txt"
ls -l "$OUTPUT"
