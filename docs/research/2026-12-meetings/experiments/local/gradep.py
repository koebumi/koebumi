# 選んだ文に答えがあるか。gold（一節の目印）か expect（答えの語）のどちらかを文が満たせば正解。引数: cases results [v]
import json,sys,re,unicodedata
from collections import defaultdict
cs={c["id"]:c for c in json.load(open(sys.argv[1]))["cases"]}; G=json.load(open("gold.json")); R=json.load(open(sys.argv[2])); T=defaultdict(lambda:[0,0,0]); ts=[]
for r in R:
    c=cs[r["id"]]; a=r.get("answer",""); g=c.get("gold") or G.get(c["id"]); none=r.get("source",0)==0
    n=re.sub(r"[ \t*]","",unicodedata.normalize("NFKC",a))
    hit=not none and ((g and re.search(g,a)) or (c.get("expect") and all(re.search(p,a) or re.search(p,n) for p in c["expect"])))
    ok=none if c["kind"]=="not_in_doc" else bool(hit); w="o" if ok else ("-" if none else "x")
    t=T[c["kind"]]; t[0]+=ok; t[1]+=(not ok and none); t[2]+=(not ok and not none); ts.append(r["sec"])
    if len(sys.argv)>3: print(w,r["id"],c["utterance"][:40],"→",a[:90],r.get("error","")[:60],r["sec"])
ts.sort(); print({k:dict(正解=v[0],出さない=v[1],違う文=v[2]) for k,v in T.items()},"median",ts[len(ts)//2],"max",ts[-1])
