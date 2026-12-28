import json,os,re,subprocess,difflib,time
from concurrent.futures import ThreadPoolExecutor
B=os.path.expanduser('~/koebumi/build/Koebumi.app/Contents/MacOS/Koebumi')
A=[x for x in json.load(open('polish_all.json')) if x['raw']]
N=lambda s:re.sub(r'[\s、。,.，．?？!！]','',s or '')
x=max(A,key=lambda x:len(N(x['ai']))-len(N(x['plain'])))
def run(_):
    r=subprocess.run([B,'--polish',x['raw'],'--llm','appleOnDevice','--category',x.get('cat') or c,'--json'],capture_output=True,text=True,timeout=50)
    return json.loads(r.stdout).get('out')
c='ai'
t=time.time()
with ThreadPoolExecutor(3) as e: R=list(e.map(run,range(6)))
a=N(x['plain']); first=N(x['ai'])
print('spoken',len(a),'first run',len(first),'repeat',[len(N(r)) for r in R],'identical to first',sum(N(r)==first for r in R),round(time.time()-t,1),'s')
