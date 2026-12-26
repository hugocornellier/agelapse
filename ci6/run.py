import collections,glob,os,re,shutil,subprocess as sp,sys,time
WIN=os.name=='nt'; HERE=os.path.dirname(os.path.abspath(__file__)); HEAD=os.environ['REVB1_HEAD']; MAIN='4ae05b62813c7cc86430a9c9dec2a6265cb54277'
T0=time.time(); F='flutter.bat' if WIN else 'flutter'
def say(*a): print('%5d'%(time.time()-T0),*a,flush=True)
def sh(*a,**k): return sp.run(a,stdout=sp.PIPE,stderr=sp.STDOUT,text=True,errors='replace',**k).stdout
def go(sha):
    print(sh('git','checkout','-q','-f',sha)); say('ON',sh('git','log','--oneline','-1').strip()); print(sh(F,'pub','get','--enforce-lockfile')[-300:])
def deaths():
    try: return open('/tmp/deaths.txt').read().splitlines()
    except FileNotFoundError: return []
def batch(name,files,jobs):
    before=len(deaths())
    out=sh(F,'test','-v','-r','expanded','-j',str(jobs),*files)
    codes=collections.Counter(re.findall(r'exited with code=(-?\d+)',out))
    red=sorted(set(re.findall(r'(\w+_test\.dart): (.*?) (?:- did not complete )?\[E\]',out)))
    end=[l for l in out.splitlines() if re.search(r'\+\d+.*(All tests passed|Some tests failed)',l)]
    say(name,'files',len(files),'codes',dict(codes),'rounds',re.findall(r'DEATH \w+ rounds (\d+)',out),'|',(end or ['NO END'])[-1][-80:])
    for r in red: say('  RED',*r)
    for l in sorted(set(re.findall(r'Shell subprocess[^\n]*',out))): say('  TOOL:',l)
    for l in deaths()[before:]: say('  DEATH',l)
    if not end or 'Failed to load' in out: print(out[-3000:])
    for f in re.findall(r'(?s)Expected:.{0,400}',out)[:3]: print(f)
    return len(red)
def orig(n,rounds,tag):
    src=open('test/services/cancelled_file_work_test.dart',encoding='utf8').read(); fs=[]
    for i in range(n):
        f='test/services/zz%02d_test.dart'%i; open(f,'w',encoding='utf8').write(src); fs.append(f)
    for r in range(rounds): batch(f'{tag} ORIG {r+1}',fs,3)
    for f in fs: os.remove(f)
def stress(tag,n,kinds=('pure','perop','pool')):
    for k in kinds:
        fs=[]
        for i in range(n):
            f='test/services/zz%s%02d_test.dart'%(k,i); shutil.copy(os.path.join(HERE,k+'_test.dart'),f); fs.append(f)
        batch(f'{tag} STRESS {k}',fs,3)
        for f in fs: os.remove(f)
def cores():
    if WIN: return
    cs=sorted(glob.glob('/tmp/cores/*'),key=os.path.getmtime); say('CORES',len(cs),[os.path.basename(c) for c in cs][:40])
    exe=sh('bash','-c','ls "$(dirname $(readlink -f $(which flutter)))"/cache/artifacts/engine/linux-x64/flutter_tester.real').strip()
    for c in cs[:8]:
        o=sh('gdb','-batch','-ex','set pagination off','-ex','p $_siginfo._sifields._sigfault.si_addr','-ex','info registers rip rsp rbp','-ex','x/6i $rip','-ex','bt 45','-ex','info threads','-ex','thread apply all bt 14',exe,c)
        print('=== CORE',c); print('\n'.join(l for l in o.splitlines() if not l.startswith('[New LWP'))[:9000],flush=True)
    for c in cs: os.remove(c)
go(HEAD)
stress('HEAD',9); cores()
orig(25,int(os.environ.get('REVB1_ORIG','12')),'HEAD'); cores()
go(MAIN); stress('MAIN',9); cores()
say('REVB1 DONE')
