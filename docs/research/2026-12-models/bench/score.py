# 読みと表記の両方で CER を出す
import json,sys,subprocess
B=sys.argv[1]
def dist(a,b):
    p=list(range(len(b)+1))
    for i,x in enumerate(a,1):
        c=[i]
        for j,y in enumerate(b,1): c.append(min(p[j]+1,c[-1]+1,p[j-1]+(x!=y)))
        p=c
    return p[-1]
def rd(xs):
    o=subprocess.run([f"{B}/reading"],input="\n".join(x.replace("\n"," ") for x in xs)+"\n",capture_output=True,text=True).stdout.split("\n")
    return o[:len(xs)]
for lab in sys.argv[2:]:
    R=json.load(open(f"{B}/data/result-{lab}.json")); r,h=rd([x["ref"] for x in R]),rd([x["hyp"] for x in R])
    e=sum(map(dist,r,h)); n=sum(map(len,r)); ms=sorted(x["ms"] for x in R)
    print(f"{lab:28s} n={len(R)} reading-CER {100*e/n:5.2f}%  text-CER {100*sum(x['err'] for x in R)/sum(x['n'] for x in R):5.2f}%  p50 {ms[len(ms)//2]:.0f}ms p90 {ms[int(len(ms)*.9)]:.0f}ms")
