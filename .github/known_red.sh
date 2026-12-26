#!/bin/bash
# Throwaway: known_red.sh [log]: the whole unit suite once on Windows. Green only when the failing tests are exactly
# the six that are red on main too. With a log it reads that instead of running the tests.
log=$1
if [ -z "$log" ]; then log=$(mktemp); flutter test --reporter expanded > "$log" 2>&1; echo "flutter test rc=$?"; fi
want=$(sort <<'N'
test/assets/bundled_face_models_test.dart: pubspec.yaml lists the folder as an asset
test/models/video_codec_test.dart: VideoCodec availableCodecs opaque codecs are platform-appropriate
test/services/face_stabilizer_no_composite_test.dart: saveStabilizedImage does not composite transparent PNGs onto black
test/services/shared_photo_storage_test.dart: F4: trash keeps a copy until the photo leaves the trash restored before the dialog: no dialog, the gallery file stays
test/services/shared_photo_storage_test.dart: fix3 F2: photos in the trash stay out of the gallery a rename while the consent is queued leaves that photo
test/utils/settings_utils_test.dart: SettingsUtil Video Codec/Background Fallbacks loadVideoCodec returns h264 when stored codec unavailable on platform
N
)
got=$(tr -d '\r' < "$log" | grep -a '\[E\]$' | sed -E 's/ \[E\]$//; s/^.*[0-9]+:[0-9]{2} \+[0-9]+( ~[0-9]+)?( -[0-9]+)?: //; s#^(loading )?.*/agelapse/agelapse/#\1#' | sort -u)
count=$(tr -d '\r' < "$log" | grep -aoE '[0-9]+:[0-9]{2} \+[0-9]+.*(Some tests failed|All tests passed).*' | tail -1)
echo "SUITE | $count"; echo "$got" | sed 's/^/FAILED /'
passed=$(echo "$count" | sed -nE 's/^[^+]*\+([0-9]+).*/\1/p')
if [ "$got" = "$want" ] && [ "${passed:-0}" -gt 2700 ]; then echo "ONLY THE SIX OLD ONES"; exit 0; fi
echo "NOT THE SIX OLD ONES:"; diff <(echo "$want") <(echo "$got")
tr -d '\r' < "$log" | grep -a -A 25 '\[E\]$' | head -400; tail -30 "$log"
exit 1
