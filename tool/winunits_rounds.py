import json,subprocess,sys,time,shutil,os
# usage: rounds.py <rounds> [paths...]
sys.stdout.reconfigure(encoding='utf-8',errors='replace')
n=int(sys.argv[1]); paths=sys.argv[2:]; bad=0; skipsets=None
fl=shutil.which('flutter')
for r in range(1,n+1):
    jf=f'round{r}.json'
    if os.path.exists(jf): os.remove(jf)
    t=time.time()
    with open(f'round{r}.log','wb') as out:
        rc=subprocess.call([fl,'test','-r','expanded',f'--file-reporter=json:{jf}']+paths,stdout=out,stderr=subprocess.STDOUT)
    tests={};suites={};fail=[];skip=[];ok=0;done=None;errs={};loads=0
    for line in open(jf,encoding='utf-8',errors='replace'):
        try:e=json.loads(line)
        except Exception:continue
        if not isinstance(e,dict):continue
        k=e.get('type')
        if k=='suite':suites[e['suite']['id']]=e['suite']['path']
        elif k=='testStart':tests[e['test']['id']]=e['test']
        elif k=='error':errs.setdefault(e['testID'],[]).append((e['error']+'\n'+e['stackTrace'])[:1800])
        elif k=='testDone':
            x=tests[e['testID']];p=(suites.get(x['suiteID']) or '?').replace('\\','/');p=p[p.find('/test/')+1:]
            nm=f"{p} :: {x['name']}"
            if e.get('skipped'):skip.append(f"{nm} [{(x.get('metadata') or {}).get('skipReason')}]")
            elif e['result']!='success':fail.append((nm,e['testID']))
            elif not e.get('hidden'):ok+=1
        elif k=='done':done=e.get('success')
    green=rc==0 and not fail and done is True
    print(f"WHOLE ROUND {r} {'green' if green else 'RED'} +{ok} ~{len(skip)} -{len(fail)} exit={rc} done={done} {int(time.time()-t)}s",flush=True)
    for nm,i in fail:
        print('  FAILED:',nm)
        if r==1 or n>3:
            for x in errs.get(i,[]):print('     | '+x.replace('\n','\n     | '))
    s=sorted(skip)
    if s!=skipsets:
        for x in s:print('  SKIPPED:',x)
        skipsets=s
    if not green:
        bad+=1
        tail=open(f'round{r}.log',encoding='utf-8',errors='replace').read().splitlines()[-15:]
        print('  LOG TAIL:');[print('   >',x) for x in tail]
    sys.stdout.flush()
print(f'TOTAL {n-bad} of {n} green'); sys.exit(1 if bad else 0)
