"""What VideoToolbox makes of every try, with and without a profile.
probe.py make DIR FULLFFMPEG SIZES...   the photos and the list of commands
probe.py run DIR FFMPEG                 runs the list (macOS; on iOS the app does)
probe.py read DIR FULLFFMPEG            one ROW per command, then the verdicts
"""
import hashlib, json, os, re, subprocess, sys, time

TO = ('scale=out_color_matrix=bt709:out_range=tv:in_primaries=bt709:'
      'in_transfer=bt709:out_primaries=bt709:out_transfer=bt709')
FORMS = ['-allow_sw 0', '-require_sw 1', '-allow_sw 1']


def sh(args):
    r = subprocess.run(args, capture_output=True)
    return r.returncode, r.stdout, r.stderr.decode('utf8', 'replace')


def graph(px):
    rgb = 'gbrp16le' if px == 'yuv420p10le' else 'gbrp'
    return f'format={rgb},{TO},format={px}'


def make(d, full, sizes):
    os.makedirs(d, exist_ok=True)
    jobs = []
    for size in sizes:
        w, h = map(int, size.split('x'))
        n = 6 if w * h > 9500000 else 24
        kb = max(1000, w * h * 3 // 1000)
        for bits, fmt in ((8, 'rgb24'), (16, 'rgb48be')):
            rc, _, err = sh([full, '-v', 'error', '-nostdin', '-y', '-f', 'lavfi', '-i',
                             f'testsrc2=s={size}:r=24,format={fmt},noise=alls=6:allf=t,format={fmt}',
                             '-frames:v', '3', '-compression_level', '1', f'{d}/{size}-{bits}-%d.png'])
            assert rc == 0, err
            with open(f'{d}/{size}-{bits}.txt', 'w') as f:
                for i in range(n):
                    f.write(f"file '{size}-{bits}-{i % 3 + 1}.png'\nduration 0.0416667\n")
        todo = [('hevc', px, form, prof) for form in FORMS
                for px, prof in (('yuv420p', ''), ('yuv420p', 'main'),
                                 ('yuv420p10le', ''), ('yuv420p10le', 'main10'))]
        if w * h <= 9500000:
            todo += [('h264', 'yuv420p', form, '') for form in FORMS]
        for codec, px, form, prof in todo:
            id = f'j{len(jobs):03d}'
            bits = 16 if px == 'yuv420p10le' else 8
            args = ['-hide_banner', '-y', '-f', 'concat', '-safe', '0', '-i', f'{d}/{size}-{bits}.txt',
                    '-fps_mode', 'cfr', '-r', '24', '-filter_complex', f'[0:v]{graph(px)}[vout]',
                    '-map', '[vout]', '-pix_fmt', px, '-color_primaries', 'bt709', '-color_trc', 'bt709',
                    '-colorspace', 'bt709', '-c:v', f'{codec}_videotoolbox', *form.split()]
            if prof:
                args += ['-profile:v', prof]
            args += ['-b:v', f'{kb}k', '-maxrate', f'{kb * 3 // 2}k', '-bufsize', f'{kb * 3}k',
                     '-tag:v', 'hvc1' if codec == 'hevc' else 'avc1', '-g', '240', f'{d}/{id}.mp4']
            jobs.append(dict(id=id, codec=codec, size=size, px=px, form=form, prof=prof, n=n, bits=bits, args=args))
    json.dump(jobs, open(f'{d}/jobs.json', 'w'))
    print(len(jobs), 'commands')


def run(d, ff):
    for j in json.load(open(f'{d}/jobs.json')):
        t = time.time()
        try:
            r = subprocess.run([ff, '-nostdin', *j['args']], capture_output=True, timeout=300)
            rc, log = r.returncode, r.stderr.decode('utf8', 'replace')
        except subprocess.TimeoutExpired:
            rc, log = 'timeout', ''
        json.dump(dict(rc=rc, ms=int((time.time() - t) * 1000), log=log), open(f"{d}/{j['id']}.json", 'w'))


def read(d, full):
    rows, bad = {}, 0
    for j in json.load(open(f'{d}/jobs.json')):
        out = f"{d}/{j['id']}.mp4"
        try:
            r = json.load(open(f"{d}/{j['id']}.json"))
        except FileNotFoundError:
            r = dict(rc='not run', ms=0, log='')
        got = dict(rc=r['rc'], profile='-', px='-', frames=0, size=0, md5='-', psnr=0.0)
        if os.path.exists(out) and os.path.getsize(out) > 0:
            got['size'] = os.path.getsize(out)
            _, raw, err = sh([full, '-hide_banner', '-nostdin', '-i', out, '-map', '0:v', '-f', 'framemd5', '-'])
            m = re.search(r'Video: \w+ \(([^)]*)\).*?, (yuv\w+)', err)
            if m:
                got['profile'], got['px'] = m[1], m[2]
            got['frames'] = sum(1 for l in raw.decode().splitlines() if l and l[0] != '#')
            got['md5'] = hashlib.md5(raw).hexdigest()[:8]
            _, _, err = sh([full, '-hide_banner', '-nostdin', '-i', out, '-f', 'concat', '-safe', '0', '-i',
                            f"{d}/{j['size']}-{j['bits']}.txt", '-lavfi',
                            f"[0:v]settb=1/24,setpts=N,format={j['px']}[a];[1:v]settb=1/24,setpts=N,{graph(j['px'])}[b];[a][b]psnr",
                            '-f', 'null', '-'])
            m = re.findall(r'average:([\d.]+)', err)
            got['psnr'] = float(m[-1]) if m else 0.0
        notes = [l.strip()[:150] for l in r['log'].splitlines()
                 if re.search(r'error|profile|cannot|fail', l, re.I) and 'configuration' not in l]
        rows[j['size'], j['codec'], j['px'], j['form'], j['prof']] = got
        print('ROW', j['size'], j['codec'], j['px'], '|', j['form'], j['prof'], '| rc', got['rc'], got['profile'],
              got['px'], f"{got['frames']}/{j['n']}", '|', got['size'], 'bytes', got['md5'],
              f"psnr {got['psnr']:.2f} | {r['ms'] / 1000:.1f}s |", ' ; '.join(notes[:3]), flush=True)
    for (size, codec, px, form, prof), g in rows.items():
        if not prof:
            continue
        bare = rows[size, codec, px, form, '']
        full_ok = g['rc'] == 0 and g['frames'] > 0
        says = []
        if bare['rc'] == 0 and bare['frames'] > 0 and not full_ok:
            says.append('REFUSED ONLY WITH THE PROFILE')
        if full_ok and g['frames'] < bare['frames']:
            says.append('FEWER FRAMES')
        if full_ok and g['px'] != px:
            says.append('WRONG PIXEL FORMAT ' + g['px'])
        if full_ok and g['psnr'] < 33:
            says.append(f"WRONG PICTURE {g['psnr']:.1f}")
        bad += len(says)
        same = 'same video' if g['md5'] == bare['md5'] and g['size'] == bare['size'] else 'another video'
        print('VERDICT', size, codec, px, form, prof, ':', ', '.join(says) or 'ok', '|', same if full_ok else 'no video',
              f"| bare: rc {bare['rc']} {bare['profile']} {bare['px']} psnr {bare['psnr']:.1f}")
    print('PROBE', 'BAD' if bad else 'GOOD', bad, 'of', len(rows))
    sys.exit(1 if bad else 0)


what, d, *rest = sys.argv[1:]
if what == 'make':
    make(d, rest[0], rest[1:])
elif what == 'run':
    run(d, rest[0])
else:
    read(d, rest[0])
