#!/usr/bin/env bash
# Checks that an FFmpeg has everything the app asks for and needs no library of
# the system.
#
#   tool/ffmpeg_linux/check.sh <ffmpeg>
#
# Needs gcc, readelf and ffprobe.
set -euo pipefail
ffmpeg=${1:?usage: check.sh <ffmpeg>}

fail() { echo "::error::$*"; exit 1; }

if readelf -d "$ffmpeg" | grep NEEDED; then
  fail "$ffmpeg needs the libraries above from the system"
fi

"$ffmpeg" -hide_banner -version

# x265 opens a libx265 of the system for a bit depth it was built without, and
# the program dies. These stand in for one.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '%s\n' '#include <unistd.h>' \
  '__attribute__((constructor)) static void opened(void) { _exit(97); }' |
  gcc -shared -fPIC -x c -o "$work/libx265.so" -
for depth in main main10 main12; do
  cp "$work/libx265.so" "$work/libx265_$depth.so"
done

# Every codec and pixel format VideoCodec asks for on Linux, and what ffprobe
# reads in the file. FFmpeg quietly makes 8-bit video when x265 has no 10-bit
# part. (An alpha channel is a second video in the file: ffprobe names it 1.)
while IFS='|' read -r codec format file expected; do
  status=0
  LD_LIBRARY_PATH=$work "$ffmpeg" -v error -y -f lavfi \
    -i color=black:size=128x128:rate=10:duration=0.5 -c:v "$codec" \
    -pix_fmt "$format" "$work/$file" </dev/null || status=$?
  [ "$status" -ne 97 ] || fail "$codec in $format opens the x265 of the system"
  [ "$status" -eq 0 ] || fail "$codec in $format ends with $status"
  made=$(ffprobe -v error \
    -show_entries stream=profile,pix_fmt:stream_tags=alpha_mode \
    -of default=noprint_wrappers=1:nokey=1 "$work/$file" | paste -sd ' ' -)
  [ "$made" = "$expected" ] || fail "$codec in $format makes $made"
  echo "$codec in $format makes $made"
done <<'LIST'
libx264|yuv420p|h264.mp4|High yuv420p
libx265|yuv420p|hevc.mp4|Main yuv420p
libx265|yuv420p10le|hevc10.mp4|Main 10 yuv420p10le
libvpx-vp9|yuva420p|vp9.webm|Profile 0 yuv420p 1
LIST

# has <list> <word>...: every word is in what `ffmpeg -<list>` prints.
has() {
  local list=$1 name printed; shift
  printed=$("$ffmpeg" -hide_banner "-$list" | awk '{ print $2 }')
  for name in "$@"; do
    grep -qx "$name" <<<"$printed" || fail "$name is missing from -$list"
  done
}
has encoders libx264 libx265 libvpx-vp9 png tiff
has decoders png tiff mjpeg
has muxers mp4 webm image2
has demuxers concat image2 tiff_pipe png_pipe jpeg_pipe
has filters split format scale crop gblur overlay colorchannelmixer color \
  lutrgb drawtext sendcmd setparams
# Without them Hindi or Arabic text comes out wrong, and nothing says so.
for library in libharfbuzz libfribidi; do
  "$ffmpeg" -hide_banner -buildconf | grep -q -- "--enable-$library" ||
    fail "$library is missing"
done
echo "$ffmpeg has every part the app uses"
