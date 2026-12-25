#!/bin/bash
# Size and speed of each encoder choice, then what each way of checking the finished file costs.
FF=$1; W=$2; mkdir -p $W/keep
swiftc -O ci_vtloss/dec.swift -o $W/dec || exit 1
t() { python3 - "$@" <<'P'
import subprocess,sys,time
t=time.time(); r=subprocess.run(sys.argv[2:],capture_output=True,text=True); print('TIME',sys.argv[1],round(time.time()-t,2),'s',(r.stdout+r.stderr).strip().replace('\n',' ')[-160:],flush=True)
P
}
while read -u 3 codec size photos; do
  for sw in "-allow_sw 0" "-require_sw 1"; do
    f="$W/keep/$codec-$size${sw// /_}.mp4"
    python3 ci_vtloss/stress.py --ff $FF --work $W --runs 1 --jobs 1 --codec $codec --size $size --photos $photos --sw "$sw" --tag choice --save "$f"
    [ -f "$f" ] || continue
    t "decode-check $codec $size $photos $sw" $W/dec "$f"
    t "count-packets $codec $size $photos $sw" ffprobe -v error -select_streams v -count_packets -show_entries stream=nb_read_packets -of csv=p=0 "$f"
    rm -f "$f"
  done
done 3<<'L'
h264 1920x1080 900
h264 3840x2160 300
hevc 1920x1080 900
hevc 3840x2160 300
hevc10 1920x1080 900
hevc10 3840x2160 300
hevc 7680x4320 30
hevc10 7680x4320 30
L
# Many small exports at once: today's flags, the first try's and the second's. Then what each does right after.
for sw in "-allow_sw 1" "-allow_sw 0" "-require_sw 1" "-allow_sw 1"; do
  python3 ci_vtloss/stress.py --ff $FF --work $W/small --runs 500 --secs 240 --jobs 24 --size 320x180 --codec h264 --sw "$sw" --tag small --keep 4 | cut -c1-400 | tail -8
done
for c in h264 hevc hevc10; do for sw in "-allow_sw 1" "-allow_sw 0" "-require_sw 1"; do
  python3 ci_vtloss/stress.py --ff $FF --work $W/after --runs 2 --secs 200 --jobs 1 --codec $c --sw "$sw" --tag after | cut -c1-400
done; done
true
