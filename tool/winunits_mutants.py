import json,subprocess,sys,shutil,os
sys.stdout.reconfigure(encoding='utf-8',errors='replace')
W=os.name=='nt'; fl=shutil.which('flutter')
FACE='test/assets/bundled_face_models_test.dart'; NC='test/services/face_stabilizer_no_composite_test.dart'
VC='test/models/video_codec_test.dart'; SU='test/utils/settings_utils_test.dart'; SP='test/services/shared_photo_storage_test.dart'
L='lib/services/shared_photo_logic.dart'; F4='restored before the dialog: no dialog'; F2='a rename while the consent is queued'
OPQ='opaque codecs are platform-appropriate'; UNA='loadVideoCodec returns h264 when stored codec unavailable'
ST='lib/services/face_stabilizer.dart'; SIG='Future<(bool, Uint8List?)> saveStabilizedImage('
DS='lib/utils/date_stamp_utils.dart'; DT='test/utils/date_stamp_utils_test.dart'; PJ="system's own separator"; PB='as the export does'
# name, file, old, new, test, expected failing names ([] = stays green)
M=[
('asset line gone','pubspec.yaml','    - assets/face_detection_tflite/models/','    # assets/face_detection_tflite/models/',FACE,['pubspec.yaml lists']),
('asset line longer','pubspec.yaml','    - assets/face_detection_tflite/models/','    - assets/face_detection_tflite/models/x/',FACE,['pubspec.yaml lists']),
('composite inside the body',ST,SIG,SIG+' /*compositeBlackPngBytes*/ ',NC,['does not composite']),
('composite before the method',ST,SIG,' /*compositeBlackPngBytes*/ '+SIG,NC,[]),
('composite after the method',ST,None,'\n// compositeBlackPngBytes\n',NC,[]),
('windows offers hevc','lib/models/video_codec.dart','if (Platform.isWindows) return [h264];','if (Platform.isWindows) return [h264, hevc];',VC,[OPQ] if W else []),
('windows offers hevc (settings)','lib/models/video_codec.dart','if (Platform.isWindows) return [h264];','if (Platform.isWindows) return [h264, hevc];',SU,[UNA] if W else []),
('linux loses hevc','lib/models/video_codec.dart','    return [h264, hevc];','    return [h264];',VC,[] if W else [OPQ]),
('linux loses hevc (settings)','lib/models/video_codec.dart','    return [h264, hevc];','    return [h264];',SU,[] if W else [UNA]),
('namesFor splits on / (old code)',L,'p.basename(e.path),',"e.path.split('/').last,",SP,[F2] if W else []),
('removeFor wants / (old code)',L,'p.basename(e.path) == name',"e.path.endsWith('/$name')",SP,[F4] if W else []),
('namesFor finds nothing',L,'if (e.projectId == projectId) p.basename(e.path),','if (e.projectId == -9) p.basename(e.path),',SP,[F2]),
('removeFor finds nothing',L,'p.basename(e.path) == name','p.basename(e.path) == null',SP,[F4]),
('date stamp batch splits on / (old code)',DS,'final filename = p.basename(inputPath);',"final filename = inputPath.split('/').last;",DT,[PB] if W else []),
('date stamp parse splits on / (old code)',DS,'p.basename(filename).split',"filename.split('/').last.split",DT,[PJ] if W else []),
('date stamp batch keeps the whole path',DS,'final filename = p.basename(inputPath);','final filename = inputPath;',DT,[PB]),
('date stamp draws nothing',DS,'textPainter.paint(canvas, adjustedOffset);','adjustedOffset;',DT,[PB]),
]
bad=0
for name,f,old,new,test,want in M:
    orig=open(f,'rb').read()
    if old is None: mut=orig+new.encode()
    else:
        assert orig.count(old.encode())==1,(name,orig.count(old.encode())); mut=orig.replace(old.encode(),new.encode())
    open(f,'wb').write(mut)
    try:
        if os.path.exists('m.json'):os.remove('m.json')
        r=subprocess.run([fl,'test','--no-pub','-r','expanded','--file-reporter=json:m.json',test],stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    finally: open(f,'wb').write(orig)
    t={};red=[];ran=0
    for l in open('m.json',encoding='utf-8',errors='replace'):
        try:e=json.loads(l)
        except Exception:continue
        if e.get('type')=='testStart':t[e['test']['id']]=e['test']['name']
        if e.get('type')=='testDone':
            if not e['hidden']:ran+=1
            if e['result']!='success':red.append(t[e['testID']])
    ok=ran>0 and (r.returncode!=0)==bool(want) and all(any(w in x for x in red) for w in want) and not any(x.startswith('loading ') for x in red)
    bad+=not ok
    print(f"MUTANT {'as expected' if ok else 'WRONG'}: {name}: want {'red' if want else 'green'}, ran {ran}, red {red}",flush=True)
    if not ok:print(r.stdout.decode('utf-8','replace')[-2500:])
print('MUTANTS wrong:',bad);sys.exit(1 if bad else 0)
