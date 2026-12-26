# loop.sh TAG SECONDS CMD...: runs CMD MODE SECONDS over and over, counts the deaths
tag=$1; secs=$2; shift 2
for mode in nokill early twice after busyearly busyafter; do
  end=$(($(date +%s) + secs)); died=0; runs=0; its=0
  while [ $(date +%s) -lt $end ]; do
    left=$((end - $(date +%s))); [ $left -lt 1 ] && left=1
    runs=$((runs + 1)); "$@" $mode $left > out.log 2>&1; rc=$?
    k=$(grep -E '^(at|done) ' out.log | tail -n 1 | tr -dc 0-9); its=$((its + ${k:-0}))
    if [ $rc != 0 ]; then died=$((died + 1)); [ $died = 1 ] && { echo "KILL $tag $mode first death rc=$rc"; grep -v '^at ' out.log | head -n 60 | cut -c1-200; }; fi
  done
  echo "KILL $tag $mode: $died deaths, about $its isolates"
done
