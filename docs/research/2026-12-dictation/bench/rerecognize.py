import json,os,subprocess,wave,struct,math
p=os.path.expanduser('~/Library/Application Support/Koebumi/')
d=json.load(open(p+'history.json'))
f=[x for x in d if '認識できません' in (x.get('errorMessage') or '')]
B=os.path.expanduser('~/koebumi/build/Koebumi.app/Contents/MacOS/Koebumi')
out=[]
for x in sorted(f,key=lambda x:x['date']):
    a=p+'Audio/'+x['audioFile']
    if not os.path.exists(a): out.append((x['date'][:16],x['duration'],None,None,'missing')); continue
    w=wave.open(a); n=w.getnframes(); s=struct.unpack('<%dh'%(n*w.getnchannels()),w.readframes(n)); r=w.getframerate()
    fr=int(r*.03); lv=[math.sqrt(sum(v*v for v in s[i:i+fr])/fr)/32768 for i in range(0,max(len(s)-fr,1),fr)] if n>fr else [0]
    pk=max(lv); db=20*math.log10(pk+1e-7); act=sum(1 for v in lv if v>0.01)*.03
    r=subprocess.run([B,'--transcribe',a,'--stt','local','--stt-model','haas-ja-v1.5','--llm','none','--json'],capture_output=True,text=True,timeout=90)
    out.append((x['date'][:16],round(x['duration'],1),round(db,1),round(act,2),r.returncode,r.stdout,r.stderr[-200:]))
json.dump(out,open('out.json','w'),ensure_ascii=False)
print(len(out)); 
