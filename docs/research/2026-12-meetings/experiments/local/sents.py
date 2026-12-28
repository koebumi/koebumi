# 上位 k の一節を文に分ける。引数: ctx k out
import json,sys,re
ctx=json.load(open(sys.argv[1])); k=int(sys.argv[2]); out={}
def sp(t):
    r=[]
    for l in t.split("\n"):
        l=l.strip()
        if not l or re.fullmatch(r"[|\s:-]+",l): continue
        for x in re.split(r"(?<=。)(?![）」])",l):
            x=x.strip()
            if len(x)>=6: r.append(x)
    return r
for i,L in ctx.items(): out[i]=[dict(head=x["head"],text=s) for x in L[:k] for s in sp(x["text"])]
json.dump(out,open(sys.argv[3],"w"),ensure_ascii=False); n=sorted(len(v) for v in out.values()); print("文の数 中央",n[len(n)//2],"最大",n[-1])
