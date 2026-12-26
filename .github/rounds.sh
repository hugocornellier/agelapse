#!/bin/bash
# Throwaway: rounds.sh <platform> <rounds> <device or "unit"> <test>...
# Runs every test on its own, <rounds> times. Prints "ROUND <platform> <n> <test> rc=<code> | <count line>".
# Red if any round is red. A round that is red stops nothing: the other rounds still say how often it happens.
platform=$1; rounds=$2; device=$3; shift 3
bad=0; sum=$(mktemp)
for n in $(seq 1 "$rounds"); do
  for t in "$@"; do
    log=$(mktemp); rc=0; start=$SECONDS
    if [ "$device" = unit ]; then
      flutter test "$t" --concurrency=1 --reporter expanded > "$log" 2>&1 || rc=$?
    elif [ "$platform" = android ]; then
      bash tool/run_android_integration.sh "$t" > "$log" 2>&1 || rc=$?
    else
      flutter test "integration_test/$t" -d "$device" ${VIDEO_DECODER:+--dart-define=VIDEO_DECODER="$VIDEO_DECODER"} --reporter expanded > "$log" 2>&1 || rc=$?
    fi
    count=$(tr -d '\r' < "$log" | grep -aE '^[0-9]+:[0-9]{2} \+[0-9]+' | tail -1)
    note=""
    # The known crash of the libheif DLL while the app closes, treated as in integration.yml.
    if [ "$platform" = windows ] && [ $rc -ne 0 ] && grep -aq "tests passed" "$log" && ! grep -aq "failed" "$log"; then
      note=" (teardown crash rc=$rc, all tests passed)"; rc=0
    fi
    # Zero tests, or no count line, is not a pass.
    if [ $rc -eq 0 ] && ! grep -aq "All tests passed" "$log"; then rc=99; note=" (no 'All tests passed' line)"; fi
    grep -aq "Retrying once in the same emulator" "$log" && note="$note (launch retried)"
    if [ $rc -ne 0 ]; then bad=1; tr -d '\r' < "$log" | tail -600
    elif [ "$n" -eq 1 ]; then tr -d '\r' < "$log" | tail -150; fi
    tr -d '\r' < "$log" | grep -aiE 'skip' | head -20
    echo "ROUND $platform $n $t rc=$rc | $count |$note $((SECONDS - start))s" | tee -a "$sum"
    rm -f "$log"
  done
done
echo "===== SUMMARY"; cat "$sum"
[ $bad -eq 0 ] && echo "ALL $rounds OF $rounds GREEN on $platform" || echo "RED on $platform"
exit $bad
