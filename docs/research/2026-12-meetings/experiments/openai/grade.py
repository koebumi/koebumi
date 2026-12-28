# 引数: cases result [v]。語の一致で機械的に採点する。最後の判断は目で読む
import json,sys,re,unicodedata
from collections import defaultdict
cs={c["id"]:c for c in json.load(open(sys.argv[1]))["cases"]}; D=json.load(open(sys.argv[2])); T=defaultdict(lambda:[0,0]); v=len(sys.argv)>3
med=lambda x,q=.5:sorted(x)[min(len(x)-1,int(len(x)*q))] if x else 0
for r in D["results"]:
    c=cs[r["id"]]; k=c["kind"]; a=r["answer"]; n=re.sub(r"[ \t*]","",unicodedata.normalize("NFKC",a)); hit=all(re.search(p,a) or re.search(p,n) for p in c.get("expect",[]))
    ok=not r.get("error") and {"not_question":r["none"],"not_in_doc":r["missing"],"in_doc":not r["none"] and not r["missing"] and hit,"partial":not r["none"] and (not c.get("expect") or not r["missing"]) and hit and re.search(r"資料に(ない|は?ありません)",a) is not None}[k]
    T[k][0]+=ok; T[k][1]+=1
    if v or not ok: print("o" if ok else "x",r["id"],c["utterance"][:60],"→",(r.get("error") or a).replace("\n"," / ")[:200],r["sources"])
R=[r for r in D["results"] if not r.get("error")]; s=[r for r in R if not r["none"]]; o=D["options"]
print("==",o["model"],o["effort"],o.get("tier") or "",{k:f"{x[0]}/{x[1]}" for k,x in T.items()},"| 1行目 中央%.2f p90 %.2f 最大%.2f"%(med([r["line"] for r in s]),med([r["line"] for r in s],.9),max([r["line"] for r in s] or [0])),"| 終わり 中央%.2f"%med([r["done"] for r in s]),"| 1件 $%.5f"%(sum(r["usd"] for r in R)/max(1,len(R))),"キャッシュ",sum(r["cached"]>0 for r in R),"/",len(R))
