#!/bin/bash
# Turns the fix off, leaving the test hook: one encoder as before, file never decoded, 90% rule.
python3 - <<'P'
p='lib/utils/video_utils.dart'; s=open(p).read()
def r(a,b):
    global s
    assert s.count(a)==1,a; s=s.replace(a,b)
r("if (problem == null && VideoCodec.isVideoToolbox(encoder)) {","if (problem == '' && VideoCodec.isVideoToolbox(encoder)) {")
r("if (!result.isEncoderFailure || i == encoders.length - 1) return result;","return result;")
r("    if (lastFrameIsFinal) return lastFrame < requiredFrames;\n","")
r("    'Error encoding frame',\n","")
open(p,'w').write(s)
p='lib/models/video_codec.dart'; s=open(p).read()
r("    '$encoder -allow_sw 0',\n    '$encoder -require_sw 1',\n","")
open(p,'w').write(s)
P
git diff --stat
