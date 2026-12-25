#!/usr/bin/env python3
"""Runs the app's own Mac export command many times and checks every video strictly.
Prints one BAD line per damaged video and one SUM line. Keeps damaged videos and logs."""
import argparse,os,re,shutil,struct,subprocess,sys,time,zlib,json,concurrent.futures as cf
P=argparse.ArgumentParser()
A=P.add_argument
A('--ff',required=True); A('--check',default=shutil.which('ffmpeg')); A('--work',required=True)
A('--runs',type=int,default=40); A('--jobs',type=int,default=4); A('--codec',default='h264')
A('--size',default='1920x1080'); A('--photos',type=int,default=30); A('--fps',type=int,default=30)
A('--sw',default='-allow_sw 1'); A('--extra',default=''); A('--tag',default=''); A('--burn',type=int,default=0)
A('--keep',type=int,default=6); A('--log',default='debug'); A('--secs',type=int,default=0); A('--save',default='')
a=P.parse_args()
W,H=map(int,a.size.split('x')); ten=a.codec=='hevc10'
os.makedirs(a.work+'/bad',exist_ok=True)
def png(path,i,n):
    # photo like content: gradients plus a moving block and some noise, cheap to make
    import random
    r=random.Random(i); rows=[]
    noise=[bytes(r.randrange(256) for _ in range(W*(6 if ten else 3)//8+8)) for _ in range(16)]
    for y in range(H):
        k=noise[(y//2+i)%16]; line=(k*9)[:W*(6 if ten else 3)] if (y//40+i)%3==0 else bytes([(y*255//H+i*7)%256,(i*31)%256,(255-y*255//H)%256]*(W*(2 if ten else 1)))
        rows.append(b'\0'+line)
    raw=zlib.compress(b''.join(rows),1)
    c=lambda t,d: struct.pack('>I',len(d))+t+d+struct.pack('>I',zlib.crc32(t+d))
    open(path,'wb').write(b'\x89PNG\r\n\x1a\n'+c(b'IHDR',struct.pack('>IIBBBBB',W,H,16 if ten else 8,2,0,0,0))+c(b'IDAT',raw)+c(b'IEND',b''))
distinct=min(a.photos,30)
src=f'{a.work}/src-{W}x{H}-{"16" if ten else "8"}-{distinct}'
if not os.path.exists(src):
    os.makedirs(src+'.t')
    for i in range(distinct): png(f'{src}.t/{i}.png',i,distinct)
    os.rename(src+'.t',src)
lst=f'{src}/l{a.photos}.txt'
open(lst,'w').write(''.join(f"file '{i%distinct}.png'\nduration {1/a.fps}\n" for i in range(a.photos)))
out=a.fps
while out<10: out+=a.fps
want=a.photos*out//a.fps
enc,tag,pix={'h264':('h264_videotoolbox','avc1','yuv420p'),'hevc':('hevc_videotoolbox','hvc1','yuv420p'),'hevc10':('hevc_videotoolbox','hvc1','yuv420p10le')}[a.codec]
if ten: pix='p010le' if 'p010' in a.extra else pix
s=min(W,H); kb=100000 if s>=4320 else 50000 if s>=2160 else 20000 if s>=1440 else 14000 if s>=1080 else 8000 if s>=720 else 5000
def hang(c):
    # an encoder that never answers is a result too
    try: return subprocess.run(c,capture_output=True,text=True,errors='replace',timeout=500)
    except subprocess.TimeoutExpired as e: return subprocess.CompletedProcess(c,99,'',(e.stderr or b'').decode(errors='replace')+'\nError: no answer in 500 s')
def one(q):
    o=f'{a.work}/{os.getpid()}-{q}.mp4'
    g=f'[0:v]scale=out_color_matrix=bt709:out_range=tv:out_primaries=bt709:out_transfer=iec61966-2-1,format={pix}[vout]'
    c=a.ff.split()+['-hide_banner','-nostdin','-y','-loglevel',a.log,'-r',str(a.fps),'-f','concat','-safe','0','-i',lst,'-filter_complex',g,'-map','[vout]','-fps_mode','cfr','-r',str(out),'-pix_fmt',pix,'-color_primaries','bt709','-color_trc','iec61966-2-1','-colorspace','bt709','-c:v',enc]+a.sw.split()+['-b:v',f'{kb}k','-maxrate',f'{kb*3//2}k','-bufsize',f'{kb*3}k','-movflags','+faststart','-tag:v',tag,'-g','240']+[x for x in a.extra.split() if x!='p010']+[o]
    t=time.time(); p=hang(c); t=time.time()-t
    L=p.stderr
    ids=re.findall(r'Init the encoder: (\S+)',L)
    e=re.search(r'(\d+) frames encoded',L); k=re.search(r'(\d+) packets muxed',L)
    lastf=re.findall(r'frame= *(\d+)',L)[-1:]
    errs=sorted(set(re.findall(r'(?:Error|Cannot|failed|dropped|mismatch|lost)[^\n]*',L)))[:3]
    d=subprocess.run([a.check,'-v','error','-nostdin','-i',o,'-fps_mode','passthrough','-f','framehash','-hash','crc32','-'],capture_output=True,text=True,errors='replace') if os.path.exists(o) else None
    n=sum(1 for l in d.stdout.split('\n') if l and l[0]!='#') if d else 0
    derr=(d.stderr if d else 'no file')
    clean=n==want and not derr
    good=clean and p.returncode==0
    r=dict(rc=p.returncode,want=want,decoded=n,enc=e and int(e[1]),mux=k and int(k[1]),last=lastf and int(lastf[0]),ids=[i.split('.')[-1] if i.count('.')>3 else i for i in ids],errs=errs,dec=derr[:120],secs=round(t,2))
    # silent = the app sees exit 0 but the video is damaged
    r['silent']=(p.returncode==0 and not clean)
    r['bytes']=os.path.getsize(o) if os.path.exists(o) else 0
    if a.save and good: print('ENC',a.tag,a.codec,a.size,a.sw,json.dumps(r),flush=True); shutil.move(o,a.save)
    elif good: os.remove(o)
    else:
        b=f'{a.work}/bad/{a.tag}-{a.codec}-{a.size}-{os.path.basename(o)}'
        if len(os.listdir(a.work+'/bad'))<a.keep*2 and d: shutil.move(o,b)
        elif d: os.remove(o)
        open(b+'.log','w').write(' '.join(c)+'\n'+L[-400000:]+'\nDECODER '+derr)
    return good,r
burn=[subprocess.Popen([sys.executable,'-c','while 1: pass']) for _ in range(a.burn)]
bad=sil=runs=0; ids={}; T=time.time(); ts=[]
try:
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        def go(q):
            if a.secs and time.time()-T>a.secs: return None
            return one(q)
        for x in ex.map(go,range(a.runs)):
            if x is None: continue
            good,r=x; runs+=1; ts.append(r['secs'])
            key='+'.join(r['ids']) or '?'; ids[key]=ids.get(key,0)+1
            if not good:
                bad+=1; sil+=r['silent']; print('BAD',json.dumps(r),flush=True)
finally:
    for b in burn: b.kill()
ts.sort()
print('SUM',json.dumps(dict(tag=a.tag,codec=a.codec,size=a.size,photos=a.photos,fps=a.fps,jobs=a.jobs,burn=a.burn,sw=a.sw,extra=a.extra,runs=runs,bad=bad,silent=sil,ids=ids,median=ts[len(ts)//2] if ts else 0,load=[round(x) for x in os.getloadavg()])),flush=True)
