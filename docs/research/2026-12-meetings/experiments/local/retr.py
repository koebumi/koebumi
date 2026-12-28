import json,sys,re,math,time,unicodedata,urllib.request
from collections import Counter
C=json.load(open("chunks.json")); full=[c["head"]+"\n"+c["text"] for c in C]
def grams(s):
    s=[ch for ch in unicodedata.normalize("NFKC",s).lower() if ch.isalnum()]; return ["".join(s[i:i+2]) for i in range(len(s)-1)]
tf=[Counter(grams(f)) for f in full]; L=[sum(t.values()) for t in tf]; avg=sum(L)/len(L); df=Counter(k for t in tf for k in t); N=len(tf)
idf={k:math.log(1+(N-v+.5)/(v+.5)) for k,v in df.items()}
def bm(q):
    T=set(grams(q)); return [sum(idf[t]*f[t]*2.2/(f[t]+1.2*(.25+.75*l/avg)) for t in T if t in f) for f,l in zip(tf,L)]
def emb(xs):
    out=[]
    for i in range(0,len(xs),32):
        r=json.load(urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:18931/v1/embeddings",json.dumps(dict(input=xs[i:i+32])).encode(),{"content-type":"application/json"}),timeout=300)); out+=[d["embedding"] for d in sorted(r["data"],key=lambda d:d["index"])]
    return out
INS="Instruct: 会議での質問に答えるための、製品の資料の一節を探す\nQuery: "
rank=lambda s: sorted(range(len(s)),key=lambda i:-s[i])
def fuse(*ls):
    r=Counter()
    for l in ls:
        for i,d in enumerate(l[:60]): r[d]+=1/(10+i)
    return [d for d,_ in r.most_common()]
def query(c): return " ".join([x["text"] for x in c["context"][-2:]]+[c["utterance"]])
if __name__=="__main__":
    t=time.time(); V=emb(full); print("embed all %.1fs"%(time.time()-t)); json.dump(V,open("vecs.json","w"))
    cases=json.load(open(sys.argv[1]))["cases"]; gold=json.load(open("gold.json")); H={}
    for c in cases:
        g=c.get("gold") or gold.get(c["id"])
        if not g or c["kind"] not in("in_doc","partial"): continue
        q=query(c); a=rank(bm(q)); t=time.time(); v=emb([INS+q])[0]; dt=time.time()-t; b=rank([sum(x*y for x,y in zip(v,w)) for w in V])
        row=c["id"]
        for n,r in dict(bm25=a,emb=b,fuse=fuse(a,b)).items():
            p=next((i for i,d in enumerate(r) if re.search(g,full[d])),999); H.setdefault(n,[]).append(p); row+=f"  {n}={p+1}"
        print(row,"%.3f"%dt)
    for n,p in H.items(): print(n," ".join(f"@{k}={sum(x<k for x in p)}/{len(p)}" for k in(1,3,5,8,12)))
