#!/bin/bash
# Throwaway: as ten.sh, with the script of the real job.
R=build/test-results/android; red=0; retried=0; name=${1%.dart}
for i in 1 2 3 4 5 6 7 8 9 10; do
  rm -f "$R"/*.log "$R"/launch-retried
  rc=0; note=""; bash tool/run_android_integration.sh "$1" > round.log 2>&1 || rc=$?
  count=$(tr '\r' '\n' < "$R/$name.log" | grep -aE "All tests passed|Some tests failed" | tail -1)
  if [ -e "$R/launch-retried" ]; then note=" (the launch was retried)"; retried=1; fi
  if [ "$rc" -eq 0 ] && [[ "$count" != *"All tests passed"* ]]; then rc=98; fi
  echo "ROUND android $i rc=$rc$note | $count"
  if [ "$rc" -ne 0 ] || [ -n "$note" ]; then mkdir -p "$R/round-$i"; cp "$R"/*.log "$R"/logcat.txt "$R/round-$i/"; fi
  if [ "$rc" -ne 0 ]; then red=1; echo "::group::round $i"; tail -400 round.log; echo "::endgroup::"; fi
done
[ "$retried" -eq 1 ] && : > "$R/launch-retried"
[ "$red" -eq 0 ] && echo "TEN OF TEN android"
exit $red
