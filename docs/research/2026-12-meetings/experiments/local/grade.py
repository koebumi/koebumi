import json,sys,re,unicodedata
cs={c["id"]:c for c in json.load(open(sys.argv[1]))["cases"]}; R=json.load(open(sys.argv[2])); verbose=len(sys.argv)>3
from collections import defaultdict
T=defaultdict(lambda:[0,0]); ts=[]
for r in R:
    c=cs[r["id"]]; a=r.get("answer",""); n=re.sub(r"[ \t*]","",unicodedata.normalize("NFKC",a)); none=r.get("source",0)==0 or "資料にありません" in a
    if r.get("error"): ok=False; why="error "+r["error"][:80]
    elif c["kind"]=="not_in_doc": ok=none; why="作り話"
    else: ok=not none and all(re.search(p,a,re.I) or re.search(p,n,re.I) for p in c["expect"]); why="なしと答えた" if none else "語が合わない"
    T[c["kind"]][0]+=ok; T[c["kind"]][1]+=1; ts.append(r["sec"])
    if verbose or not ok: print("o" if ok else "x",r["id"],"" if ok else why,"|",c["utterance"],"→",r.get("source"),a[:110],r["sec"])
ts.sort(); print(dict(T),"median",ts[len(ts)//2],"p90",ts[int(len(ts)*.9)],"max",ts[-1])
