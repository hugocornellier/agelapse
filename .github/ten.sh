#!/bin/bash
# Throwaway. ten.sh NAME COMMAND...: the same tests ten times, red if any round is red.
name=$1; shift; red=0
for i in 1 2 3 4 5 6 7 8 9 10; do
  rc=0; note=""; "$@" > round.log 2>&1 || rc=$?
  count=$(tr '\r' '\n' < round.log | grep -aE "All tests passed|Some tests failed" | tail -1)
  # As in the real job: Windows may crash while the app is closed.
  if [ "$rc" -ne 0 ] && [ "$RUNNER_OS" = Windows ] && grep -aq "tests passed" round.log && ! grep -aq "failed" round.log; then
    note=" (exit $rc while closing, ignored as in the real job)"; rc=0
  fi
  # A round without tests is no round.
  if [ "$rc" -eq 0 ] && [[ "$count" != *"All tests passed"* ]]; then rc=98; fi
  echo "ROUND $name $i rc=$rc$note | $count"
  if [ "$rc" -ne 0 ]; then red=1; echo "::group::round $i"; tail -400 round.log; echo "::endgroup::"; fi
done
[ "$red" -eq 0 ] && echo "TEN OF TEN $name"
exit $red
