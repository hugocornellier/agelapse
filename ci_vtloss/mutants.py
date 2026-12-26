"""Each change must make a unit test fail, in the named file."""
import subprocess, sys
C = 'lib/models/video_codec.dart'
V = 'lib/utils/video_utils.dart'
TC, TE = 'test/models/video_codec_test.dart', 'test/utils/encode_result_test.dart'
P = "profile: pixFmt == 'yuv420p' ? ' -profile:v main' : '',"
M = [
    ('no profile', C, P, "profile: '',", TC),
    ('main for 10 bit too', C, P, "profile: ' -profile:v main',", TC),
    ('main10 for 10 bit', C, P, P.replace("''", "' -profile:v main10'"), TC),
    ('turned round', C, P, P.replace('==', '!='), TC),
    ('not in the hardware try', C, "'$encoder -allow_sw 0$profile'", "'$encoder -allow_sw 0'", TC),
    ('not in the software try', C, "'$encoder -require_sw 1$profile'", "'$encoder -require_sw 1'", TC),
    ('in the last try too', C, "'$encoder -allow_sw 1'", "'$encoder -allow_sw 1$profile'", TC),
    ('h264 too', C, "_videoToolboxTries('h264_videotoolbox')",
     "_videoToolboxTries('h264_videotoolbox', profile: ' -profile:v main')", TC),
    ('the first try speaks for a refusal', V, "        job.failureMessage = result.failureMessage;\n", '', TE),
]
def test(f):
    r = subprocess.run(['flutter', 'test', '--no-pub', f], capture_output=True, text=True)
    return r.returncode, r.stdout
survived = 0
for f in (TC, TE):
    rc, out = test(f)
    print('UNCHANGED', f, rc, out.strip().splitlines()[-1], flush=True)
    survived += rc != 0
for name, path, old, new, f in M:
    s = open(path).read()
    assert s.count(old) == 1, (name, s.count(old))
    open(path, 'w').write(s.replace(old, new))
    rc, out = test(f)
    open(path, 'w').write(s)
    ran = 'Some tests failed' in out and 'Failed to load' not in out and 'Compilation failed' not in out
    survived += not ran
    why = [l.strip() for l in out.splitlines() if '[E]' in l][:2]
    print('caught' if ran else 'NOT CAUGHT', '|', name, '|', why or out[-400:], flush=True)
print('MUTANTS', len(M), 'not caught or not run:', survived)
sys.exit(1 if survived else 0)
