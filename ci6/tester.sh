#!/bin/bash
# In place of flutter_tester. The tool ends a finished test with SIGKILL, which ends this script before the
# line below, so every line in the log is a tester that ended by itself.
ulimit -c unlimited
setpriv --pdeathsig KILL "$0.real" "$@"
rc=$?
echo "$(date +%T) rc=$rc $(printf '%s ' "$@" | grep -oE '[^/ ]*_test[^/ ]*' | tail -n 1)" >> /tmp/deaths.txt
exit $rc
