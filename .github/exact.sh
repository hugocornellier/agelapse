#!/bin/bash
# Throwaway. exact.sh install PLATFORM | desktop DEVICE | ios | android | linux
set -uo pipefail
run() { # NAME expected(pass|chart) FILES...
  name=$1; want=$2; shift 2
  code=0; "$@" > x.log 2>&1 || code=$?
  tr '\r' '\n' < x.log > "exact-$name.txt"
  if [ $code -ne 0 ] && [ "${RUNNER_OS:-}" = Windows ] && grep -q "All tests passed" "exact-$name.txt"; then echo "teardown crash, ignored"; code=0; fi
  echo "===== $name exit $code (wanted: $want)"
  grep -aE "^[0-9:]+ \+|LONG|MEASURE|filters probe|No decoder|got \[|Skip" "exact-$name.txt" | cut -c1-260 | awk '!s[$0]++' | head -250
  if [ $want = pass ]; then [ $code -eq 0 ] || { tail -150 "exact-$name.txt" | cut -c1-400; bad=1; }
  else # the two charts with Display P3 must fail, and nothing else
    failed=$(grep -aE "^[0-9:]+ \+.* \[E\]" "exact-$name.txt" | sed -E 's/^[0-9:]+ [^:]*: //; s/ *\[E\].*//' | sort -u)
    echo "failed tests: $failed"
    [ "$(echo "$failed" | grep -c .)" = 2 ] && [ "$(echo "$failed" | grep -cE "photos in (Display P3|both)$")" = 2 ] || { echo "NOT THE TWO CHARTS WITH DISPLAY P3"; bad=1; }
  fi
}
bad=0
facts() { "$1" -hide_banner -filters 2>/dev/null | awk '$2 ~ /^[a-z0-9_]+$/ && $3 ~ /->/ {print $2}' | tr '\n' ' '; echo; "$1" -hide_banner -buildconf | tr -d '\r' | grep -- -- | tr -s ' '; ls -l "$1"; }
case $1 in
install)
  R=$GITHUB_REPOSITORY; D=$RUNNER_TEMP/newff; mkdir -p "$D"
  case $2 in
  macos) gh run download "$FF_MACOS" -R "$R" -n ffmpeg-macos-universal -D "$D" || exit 1
    echo OLD; facts assets/ffmpeg/mac/ffmpeg; cp "$D/ffmpeg" assets/ffmpeg/mac/ffmpeg; chmod 755 assets/ffmpeg/mac/ffmpeg
    echo NEW; facts assets/ffmpeg/mac/ffmpeg; shasum -a 256 assets/ffmpeg/mac/ffmpeg; rm -rf build/macos/Build/Products/Debug/*.app;;
  windows) gh run download "$FF_WINDOWS" -R "$R" -n ffmpeg-windows-bundle -D "$D" || exit 1
    W=assets/ffmpeg/windows; echo OLD; facts $W/ffmpeg.exe; ls "$D"; cp "$D"/*.exe "$D"/*.dll $W/
    echo NEW; facts $W/ffmpeg.exe; sha256sum $W/*
    id=$(cat $W/ffmpeg.exe $W/libgcc_s_seh-1.dll $W/libwinpthread-1.dll | sha256sum | cut -c1-16)
    sed -i "s/65019d870e2e3f5f/$id/" lib/utils/video_utils.dart; grep -n "$id" lib/utils/video_utils.dart || exit 1;;
  android) gh run download "$FF_ANDROID" -R "$R" -n ffmpeg-kit-minimal-gpl-android -D "$D" || exit 1
    J=plugins/ffmpeg_kit_flutter_new/android/src/main/jniLibs; ls -l $J/*/libavfilter.so
    (cd "$D" && unzip -qo ./*.aar -d aar)
    for a in arm64-v8a armeabi-v7a x86_64; do for f in $J/$a/*.so; do n=$D/aar/jni/$a/$(basename "$f"); [ -f "$n" ] && cp "$n" "$f" || echo "not in the build: $f"; done; done
    ls -l $J/*/libavfilter.so; git status --short | head -40;;
  ios) gh run download "$FF_IOS" -R "$R" -n ffmpeg-kit-minimal-ios-xcframeworks -D "$D" || exit 1
    F=plugins/ffmpeg_kit_flutter_new/ios/ffmpeg_kit_flutter_new/Frameworks; ls $F; rm -rf $F/*.xcframework; unzip -qo "$D"/*.zip -d $F; ls $F; git status --short | grep '^ D' | head; true;;
  esac;;
desktop) # the old FFmpeg first: the export falls back, and only the chart is off
  run old chart flutter test integration_test/frame_colour_test.dart -d "$2" --reporter expanded
  bash "$0" install "$2" || exit 1
  for t in frame_colour_test mixed_frames_test exact_long_test exact_measure_test; do run new-$t pass flutter test integration_test/$t.dart -d "$2" --reporter expanded; done
  if [ "$2" = macos ]; then find build/macos -name ffmpeg -type f -exec shasum -a 256 {} \; ; fi;;
linux)
  bash tool/check_format.sh || { echo NOT FORMATTED; bad=1; }
  flutter analyze --fatal-infos . || { echo NOT ANALYSED; exit 1; }
  run unit pass xvfb-run flutter test --reporter expanded
  for t in frame_colour_test mixed_frames_test exact_long_test exact_measure_test; do run new-$t pass xvfb-run flutter test integration_test/$t.dart -d linux --reporter expanded; done;;
ios)
  for t in frame_colour_test mixed_frames_test exact_long_test exact_measure_test; do run new-$t pass flutter test integration_test/$t.dart -d "$SIMULATOR_UDID" --dart-define=VIDEO_DECODER="$VIDEO_DECODER" --reporter expanded; done
  sed -i '' 's/bool hasLutrgb = true/bool hasLutrgb = false/' lib/utils/video_utils.dart; git diff --stat lib
  run scaler chart flutter test integration_test/frame_colour_test.dart -d "$SIMULATOR_UDID" --dart-define=VIDEO_DECODER="$VIDEO_DECODER" --reporter expanded;;
android)
  for t in frame_colour_test mixed_frames_test exact_long_test exact_measure_test; do run new-$t pass env SUITE_TIMEOUT=70m bash tool/run_android_integration.sh $t.dart; done
  sed -i 's/bool hasLutrgb = true/bool hasLutrgb = false/' lib/utils/video_utils.dart; git diff --stat lib
  run scaler chart bash tool/run_android_integration.sh frame_colour_test.dart;;
esac
echo "BAD=$bad"; exit $bad
