"""Damaged photos at every place, and photos whose format changes: does the app publish exactly what
2.8.0 published, and does FFmpeg write every frame it hands to the encoder? photos.py <ffmpeg> <work folder> <encoder and its options>"""
import os,re,struct,subprocess,sys,zlib,collections
ff,D=sys.argv[1].split(),sys.argv[2]; enc=sys.argv[3].split(); os.makedirs(D,exist_ok=True)
W,H=360,640
chunk=lambda t,d: struct.pack('>I',len(d))+t+d+struct.pack('>I',zlib.crc32(t+d))
KIND={'a':(8,2),'b':(16,2),'c':(8,6),'d':(16,6)}   # bit depth, PNG colour type (2 RGB, 6 RGBA)
def png(path,i,k,bad=None):
    bits,ct=KIND[k]; px=(3 if ct==2 else 4)*(bits//8)
    z=zlib.compress(b''.join(b'\0'+bytes(((x*3+y+i*7)&255) for x in range(W*px)) for y in range(0,H)),1)
    if bad=='mid': z=z[:len(z)//2]+b'\xff'*60+z[len(z)//2+60:]
    b=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',W,H,bits,ct,0,0,0))+chunk(b'IDAT',z)+chunk(b'IEND',b'')
    if bad=='cut': b=b[:len(b)//2]
    if bad=='head': b=b[:20]+b'\0'*10+b[30:]
    if bad=='junk': b=b'not a png'*50
    open(path,'wb').write(b)
for k in KIND:
    for i in range(4): png(f'{D}/{k}{i}.png',i,k)
for bad in ('mid','cut','head','junk'): png(f'{D}/{bad}.png',1,'a',bad)
BAD=('VT session restarted','Non-monotonous DTS','Non-monotonic DTS','Impossible to open','Failed to process command')
STATS='-stats_enc_pre' in subprocess.run([*ff,'-hide_banner','-h','full'],capture_output=True,text=True,errors='replace').stdout
GRAPH={'none':([],'[0:v]format=yuv420p[vout]'),
 'solid':(['-f','lavfi','-i',f'color=c=0x102030:s={W}x{H}:r=FPS,format=gbrp'],'[0:v][1:v]overlay=shortest=1:format=gbrp[base];[base]format=yuv420p[vout]'),
 'colourfirst':(['-f','lavfi','-i',f'color=c=0x102030:s={W}x{H}:r=FPS,format=gbrp'],'[1:v][0:v]overlay=shortest=1:format=gbrp[base];[base]format=yuv420p[vout]'),
 'blur':([],'[0:v]split=2[orig][bg];[bg]format=rgb24,scale=iw*3:ih*3,crop=iw/3:ih/3,gblur=sigma=8[blurred];[blurred][orig]overlay=0:0:format=gbrp[base];[base]format=yuv420p[vout]')}
total=collections.Counter(); words=collections.Counter()
def run(name,photos,fps,bg='none',pre=()):
    out=fps
    while out<10: out+=fps
    ex,g=GRAPH[bg]
    open(f'{D}/l.txt','w').write(''.join(f"file '{p}.png'\nduration {1/fps}\n" for p in photos))
    for x in ('n','o.mp4'):
        if os.path.exists(f'{D}/{x}'): os.remove(f'{D}/{x}')
    p=subprocess.run([*ff,'-hide_banner','-nostdin','-y',*pre,'-r',str(fps),'-f','concat','-safe','0','-i',f'{D}/l.txt',*[e.replace('FPS',str(fps)) for e in ex],
        '-filter_complex',g,'-map','[vout]','-fps_mode','cfr','-r',str(out),'-pix_fmt','yuv420p','-c:v',*enc,*(['-stats_enc_pre',f'{D}/n'] if STATS else []),f'{D}/o.mp4'],capture_output=True,text=True,errors='replace')
    want=len(photos)*out//fps; f=[int(x) for x in re.findall(r'frame=\s*(\d+)',p.stderr)]
    w=[int(x) for x in re.findall(r'frame=\s*(\d+)[^\r\n]*Lsize=',p.stderr)]; got=w[-1] if w else None
    handed=open(f'{D}/n').read().count('\n') if STATS and os.path.exists(f'{D}/n') else None
    last=max(f,default=0); why=''
    if p.returncode: why=f'rc {p.returncode}'
    elif any(b in p.stderr for b in BAD): why='line'
    elif not os.path.exists(f'{D}/o.mp4') or not os.path.getsize(f'{D}/o.mp4'): why='no file'
    elif want>=30 and 0<last<want*.9: why='under 90 percent'
    group=name.split()[0]; total[group,'runs']+=1
    total[group,'short']+=got is not None and got<want; total[group,'no closing count']+=got is None
    if why: total[group,'refused as 2.8.0: '+why]+=1
    readable=sum(q[1:].isdigit() for q in photos)*out//fps
    if group=='damaged' and got!=readable: total[group,'not exactly the damaged photos']+=1; print('COUNT',name,bg,fps,list(pre),'readable',readable,'got',got,flush=True)
    if STATS and handed!=got:
        total[group,'WRONG']+=1; print('WRONG handed',handed,'written',got,name,bg,fps,list(pre),p.stderr[-300:].replace('\n','~'),flush=True)
print(subprocess.run([*ff,'-version'],capture_output=True,text=True).stdout.split('\n')[0],'| cpus',os.cpu_count(),flush=True)
good=[f'a{i%4}' for i in range(40)]
def with_bad(n,places,kind): return [kind if i in places else good[i%40] for i in range(n)]
for kind in ('mid','cut','head','junk'):
    for n,places in ((40,[0]),(40,[1]),(40,[19]),(40,[37]),(40,[38]),(40,[39]),(40,[9,10,11]),(40,range(30,40)),(40,range(0,40,3)),(3,[1]),(2,[0]),(2,[1])):
        for fps in (1,4,30): run(f'damaged {kind} {n} {list(places)}',with_bad(n,places,kind),fps)
    for n in (1,2,3,16,17,60)+((600,) if kind=='cut' else ()):
        for places in {(0,),(n//2,),(n-1,),(0,n//2,n-1),tuple(range(n))}:
            for th in (1,2,16,32): run(f'damaged {kind} {n} {list(places)[:4]}',with_bad(n,places,kind),30,pre=('-threads',str(th)))
    for th in (1,2,16,32):
        for places in ([0],[19],[39],range(0,40,3)): run(f'damaged {kind} 40 {list(places)}',with_bad(40,places,kind),30,pre=('-threads',str(th)))
    for bg in ('solid','blur'):
        for places in ([0],[19],[39]): run(f'damaged {kind} 40 {list(places)}',with_bad(40,places,kind),4,bg)
for bg in GRAPH:
    for fps in (1,3,4,9,10,24,30,60):
        for seq in ('aaaabbbb','abababab','abcdabcd','acacacac','aaaaaaab','baaaaaaa'):
            run(f'mixed {seq}',[f'{k}{i%4}' for i,k in enumerate(seq)],fps,bg)
print('SUM',sys.argv[3].split()[0],{f'{a} {b}':v for (a,b),v in sorted(total.items())},flush=True)
sys.exit(any(k[1]=='WRONG' for k in total))
