# speech.cpp のワーカーに 1 発話ずつ渡し、CER と 1 発話の時間を測る
import json,sys,subprocess,base64,time,unicodedata,re,statistics as st,itertools
B,model,label=sys.argv[1:4]; opts=json.loads(sys.argv[4]) if len(sys.argv)>4 else {}
only=sys.argv[5] if len(sys.argv)>5 else "manifest.json"
man=json.load(open(f"{B}/data/{only}"))
def norm(s): 
    s=unicodedata.normalize("NFKC",s or "").lower()
    return "".join(c for c in s if unicodedata.category(c)[0] in "LN" or c=="ー")
def dist(a,b):
    p=list(range(len(b)+1))
    for i,x in enumerate(a,1):
        c=[i]
        for j,y in enumerate(b,1): c.append(min(p[j]+1,c[-1]+1,p[j-1]+(x!=y)))
        p=c
    return p[-1]
t0=time.time()
w=subprocess.Popen([f"{B}/speech/speech","worker",model],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True)
def read(id=None):
    while True:
        l=w.stdout.readline()
        if not l: raise SystemExit("worker died")
        m=json.loads(l)
        if m["type"]=="fatal": raise SystemExit(m)
        if m["type"]=="ready" or (id and m.get("id")==id and m["type"] in("end","error","cancelled")): return m
read(); load=time.time()-t0
res=[];
for i,u in enumerate(man):
    pcm=open(u["wav"],"rb").read()
    k=pcm.find(b"data"); pcm=pcm[k+8:]
    t=time.time()
    w.stdin.write(json.dumps({"type":"chunk","id":str(i),"seq":0,"pcm":base64.b64encode(pcm).decode()})+"\n")
    w.stdin.write(json.dumps({"type":"transcribe","id":str(i),"sample_rate":16000,**opts})+"\n"); w.stdin.flush()
    m=read(str(i)); dt=time.time()-t
    if m["type"]!="end": print(m); continue
    r=norm(u["ref"]); h=norm(m["text"])
    res.append(dict(id=u["id"],ref=u["ref"],hyp=m["text"],err=dist(r,h),n=len(r),ms=dt*1000,sec=u["sec"]))
rss=subprocess.run(["ps","-o","rss=","-p",str(w.pid)],capture_output=True,text=True).stdout.strip()
w.stdin.close(); w.wait()
json.dump(res,open(f"{B}/data/result-{label}.json","w"),ensure_ascii=False,indent=1)
by={}
for r in res: by.setdefault(r["id"].rsplit("-",1)[0],[]).append(r)
cer=lambda rs:100*sum(r["err"] for r in rs)/max(1,sum(r["n"] for r in rs))
ms=sorted(r["ms"] for r in res)
print(f"{label}: CER {cer(res):.2f}% | "+" ".join(f"{k} {cer(v):.2f}%" for k,v in by.items())+f" | p50 {st.median(ms):.0f}ms p90 {ms[int(len(ms)*.9)]:.0f}ms | load {load:.1f}s rss {int(rss or 0)/1024:.0f}MB")
