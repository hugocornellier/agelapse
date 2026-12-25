import subprocess,sys,numpy as np
from PIL import Image
T,FF=sys.argv[1],sys.argv[2]
cols=np.array([[212,115,72],[200,30,30],[30,180,40],[30,40,200],[230,190,160],[128,128,128]],np.uint8)
im=np.zeros((384,384,3),np.uint8)
for i,c in enumerate(cols): im[(i//3)*192:(i//3)*192+192,(i%3)*128:(i%3)*128+128]=c
Image.fromarray(im).save(T+'/f1.png'); Image.fromarray(im).save(T+'/f2.png')
rgba=np.dstack([im,np.full(im.shape[:2],255,np.uint8)]); Image.fromarray(rgba).save(T+'/a1.png'); Image.fromarray(rgba).save(T+'/a2.png')
for n in 'fa': open(f'{T}/{n}.txt','w').write(f"file '{T}/{n}1.png'\nduration 0.1\nfile '{T}/{n}2.png'\nduration 0.1\n")
def dec(p,ch):
    # decode planes ourselves, apply the BT.709 limited matrix the file is tagged with
    o=subprocess.run(['ffmpeg','-v','error','-i',p,'-frames:v','1','-f','rawvideo','-pix_fmt','yuv444p','-'],capture_output=True).stdout
    y,u,v=np.frombuffer(o,np.uint8).reshape(3,384,384).astype(float)
    y=(y-16)/219;u=(u-128)/224;v=(v-128)/224
    return np.clip(np.dstack([y+1.5748*v,y-0.187324*u-0.468124*v,y+1.8556*u])*255,0,255)
def run(name,inp,fc,pix='yuv420p',enc=('libx264',),extra=()):
    out=f'{T}/o.mp4'
    c=[FF,'-v','error','-y',*extra,'-r','10','-f','concat','-safe','0','-i',f'{T}/{inp}.txt','-filter_complex',fc,'-map','[v]','-fps_mode','cfr','-r','30','-pix_fmt',pix,'-color_primaries','bt709','-color_trc','bt709','-colorspace','bt709','-c:v',*enc,'-b:v','14000k',out]
    r=subprocess.run(c,capture_output=True,text=True)
    if r.returncode: print(name,'FAILED',r.stderr[-300:]);return
    a=dec(out,0); res=[a[(i//3)*192+96,(i%3)*128+64].round().astype(int).tolist() for i in range(6)]
    e=np.abs(np.array(res)-cols).max(); tg=subprocess.run(['ffprobe','-v','error','-show_entries','stream=color_range,color_space,color_transfer,color_primaries','-of','csv=p=0',out],capture_output=True,text=True).stdout.strip();print(f'{name:34s} maxerr {e:3d} [{tg}]',res)
vt=('h264_videotoolbox',); e=vt if len(sys.argv)>3 else ('libx264',)
print('source',cols.tolist())
run('plain (today)','f','[0:v]format=yuv420p[v]',enc=e)
run('scale out_color_matrix=bt709','f','[0:v]scale=out_color_matrix=bt709:out_range=tv,format=yuv420p[v]',enc=e)
TG='scale=in_primaries=bt709:out_primaries=bt709:in_transfer=bt709:out_transfer=bt709:out_color_matrix=bt709:out_range=tv'
run('scale full tags','f',f'[0:v]{TG},format=yuv420p[v]',enc=e)
bg=('-f','lavfi','-i','color=c=0x808080:s=384x384:r=30')
run('solid bg overlay (today)','a','[0:v][1:v]overlay=shortest=1,format=yuv420p[v]',enc=e,extra=bg)
run('blur bg overlay (today)','a','[0:v]split=2[orig][bg];[bg]format=rgb24,scale=iw*3:ih*3,crop=iw/3:ih/3,gblur=sigma=7[b];[b][orig]overlay=0:0,format=yuv420p[v]',enc=e)
run('solid bg overlay gbrp + 709','a','[0:v][1:v]overlay=shortest=1:format=gbrp,scale=out_color_matrix=bt709:out_range=tv,format=yuv420p[v]',enc=e,extra=bg)
run('blur bg gbrp + 709','a','[0:v]split=2[orig][bg];[bg]format=rgb24,scale=iw*3:ih*3,crop=iw/3:ih/3,gblur=sigma=7[b];[b][orig]overlay=0:0:format=gbrp,scale=out_color_matrix=bt709:out_range=tv,format=yuv420p[v]',enc=e)
