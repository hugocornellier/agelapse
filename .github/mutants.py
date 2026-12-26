# Each mutant takes one part of the fix out. The named tests must fail, and only by a failed test.
import subprocess,re,sys
F='test/services/frame_colour_service_test.dart'; D='test/utils/dir_utils_test.dart'; TS='test/services/thumbnail_service_test.dart'
W='await ThumbnailService.instance.waitForWrites();'
MAIN="""  static Future<void> deleteDirectoryContents(Directory directory) async {
    if (await directory.exists()) {
      await for (var entity in directory.list(recursive: false)) {
        if (entity is File) {
          await entity.delete();
        } else if (entity is Directory) {
          await deleteDirectoryContents(entity);
          await entity.delete(recursive: true);
        }
      }
    }
  }

"""
def main_delete(s):
    a=s.index('  static Future<void> deleteDirectoryContents'); b=s.index('  /// Whether a folder could not be deleted',a)
    return s[:a]+MAIN+s[b:]
def out(x,y,n=1,which=0):
    def f(s):
        assert s.count(x)==n,(x,s.count(x)); p=s.split(x); return x.join(p[:which+1])+y+x.join(p[which+1:])
    return f
M=[('the delete of main','lib/utils/dir_utils.dart',main_delete,D),
('a file that is gone is an error','lib/utils/dir_utils.dart',out('        } on PathNotFoundException {\n          continue;','        } on FormatException {\n          continue;'),D),
('a listed folder that is gone is an error','lib/utils/dir_utils.dart',out('    } on PathNotFoundException {\n      return;','    } on FormatException {\n      return;'),D),
('a folder that is not empty is not tried again','lib/utils/dir_utils.dart',out('const {39, 66, 145}','const {}'),D),
('every error is forgiven','lib/utils/dir_utils.dart',out('if (!_hasChanged(e) || triesLeft == 0) rethrow;','if (triesLeft == 0) rethrow;'),D),
('no end of the tries','lib/utils/dir_utils.dart',out('if (!_hasChanged(e) || triesLeft == 0) rethrow;','if (!_hasChanged(e)) rethrow;\n            if (triesLeft < -999) return;'),D),
('the reset does not wait','lib/services/database_helper.dart',out(W,''),F),
('the end of a project does not wait','lib/utils/project_utils.dart',out(W,'',2,0),F),
('the end of a photo does not wait','lib/utils/project_utils.dart',out(W,'',2,1),F),
('a new date does not wait','lib/utils/gallery_photo_operations.dart',out(W,''),F),
('the stabilizer does not say that it writes','lib/services/face_stabilizer.dart',out('=> ThumbnailService.instance.track(\n    _createStabThumbnail(stabilizedPhotoPath, imageBytes),\n  );','=> _createStabThumbnail(stabilizedPhotoPath, imageBytes);'),F),
('the writes are not kept','lib/services/thumbnail_service.dart',out('    _writes.add(write);\n',''),TS),
('the wait has no end','lib/services/thumbnail_service.dart',out('Duration(seconds: 5)','Duration(minutes: 5)'),TS),
('a finished write is kept','lib/services/thumbnail_service.dart',out('_writes.remove(write)','write.hashCode'),TS),
('a write that never ends is waited for each time','lib/services/thumbnail_service.dart',out('    _writes.removeAll(writes);\n',''),TS)]
bad=0
for name,path,f,test in M:
    old=open(path).read(); open(path,'w').write(f(old))
    a=['flutter','test','--concurrency=1','--reporter','expanded']+(['--plain-name','still being written'] if test==F else [])+[test]
    r=subprocess.run(a,capture_output=True,text=True); open(path,'w').write(old)
    failed=sorted(set(re.findall(r'(?m)^\d+:\d\d .*?: (.*) \[E\]',r.stdout)))
    ok=r.returncode!=0 and failed and 'Compilation failed' not in r.stdout+r.stderr
    bad|=not ok
    print('MUTANT','caught' if ok else 'NOT CAUGHT','|',name,'|',failed,flush=True)
    if not ok: print(r.stdout[-3000:],r.stderr[-1500:])
sys.exit(bad)
