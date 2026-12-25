#!/bin/bash
# Throwaway: the same test ten times, stopping at the first failure.
for i in $(seq 1 10); do
  code=0; flutter test "$@" > ten.log 2>&1 || code=$?
  tr -d '\r' < ten.log | grep -v "VIDEO-" | tail -15
  if [ $code -ne 0 ]; then
    if [ "$RUNNER_OS" = Windows ] && grep -q "All tests passed" ten.log; then echo "TEARDOWN CRASH in run $i"
    else echo "RUN $i FAILED ($code)"; tail -150 ten.log; exit 1; fi
  fi
  echo "RUN $i OK"
done
echo "TEN OF TEN"
