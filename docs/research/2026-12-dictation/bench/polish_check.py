import json,os,subprocess,random,time
from concurrent.futures import ThreadPoolExecutor
p=os.path.expanduser('~/Library/Application Support/Koebumi/')
B=os.path.expanduser('~/koebumi/build/Koebumi.app/Contents/MacOS/Koebumi')
d=[x for x in json.load(open(p+'history.json')) if x['mode']=='dictate' and x['status']=='success' and x['language']=='ja-JP' and x['duration']>=1]
random.seed(7); S=random.sample(d,36)
def run(*a):
    r=subprocess.run([B,*a,'--json'],capture_output=True,text=True,timeout=60)
    try: return json.loads(r.stdout)
    except Exception: return {'error':(r.stdout+r.stderr)[-150:]}
def stt(x): return run('--transcribe',p+'Audio/'+x['audioFile'],'--stt','local','--stt-model','haas-ja-v1.5','--llm','none')
t=time.time()
with ThreadPoolExecutor(3) as e: R=list(e.map(stt,S))
out=[]
for x,r in zip(S,R):
    if time.time()-t>80: break
    if not r.get('raw'): out.append({'dur':x['duration'],'raw':'','err':r.get('error')}); continue
    q=run('--polish',r['raw'],'--llm','appleOnDevice','--category',x['category'],'--prewarm')
    out.append({'dur':x['duration'],'cat':x['category'],'raw':r['raw'],'plain':r['out'],'ai':q.get('out'),'sec':q.get('out_sec'),'warn':q.get('warning') or q.get('error')})
json.dump(out,open('polish.json','w'),ensure_ascii=False,indent=1)
print(len(out),round(time.time()-t))
