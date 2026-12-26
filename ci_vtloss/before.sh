#!/bin/bash
# Turns the fix off: 2.8.0's one encoder, after which nothing is left to try and so nothing is checked.
python3 - <<'P'
p='lib/models/video_codec.dart'; s=open(p).read()
a="    '$encoder -allow_sw 0',\n    '$encoder -require_sw 1',\n"
assert s.count(a)==1
open(p,'w').write(s.replace(a,""))
P
git diff --stat
