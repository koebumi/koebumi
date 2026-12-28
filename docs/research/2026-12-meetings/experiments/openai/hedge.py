# 遅いときに同じ質問をもう 1 つ送ると、どれだけ早くなるか。1 回目が WAIT 秒で終わらなければ 2 回目を送り、両方の時刻を残す
# 引数: 出力 件数 1分あたりの件数
import sys,json,time,threading
from concurrent.futures import ThreadPoolExecutor
out,N,RPM=sys.argv[1],int(sys.argv[2]),float(sys.argv[3]); WAIT=1.5
S=__file__.rsplit("/openai/",1)[0]
sys.argv=["cue.py",S+"/eval/holdout2.json","-","--model","gpt-6-luna","--effort","low","--rules","rules-b.txt","--tail","tail-d.txt"]
import cue
cs=[c for c in cue.cs if c["kind"]!="not_question"]; A=ThreadPoolExecutor(20); B=ThreadPoolExecutor(20)
for p in(A,B): list(p.map(lambda _:cue.conn().connect(),range(4)))
def one(i):
    t=cue.tail(cs[i%len(cs)]); s=time.time(); a=A.submit(cue.call,t); r=dict(i=i,id=cs[i%len(cs)]["id"],at=s)
    try: a.result(WAIT)
    except TimeoutError:
        h=time.time()-s; b=B.submit(cue.call,t); y=b.result(); r["second"]=h+y["line"]
    x=a.result(); r.update(first=x["line"],think=x["think"],tries=x["tries"]); return r
if __name__=="__main__":
    cue.call("（準備）「はい」とだけ書いてください。"); t0=time.time(); W=ThreadPoolExecutor(20); F=[]
    for i in range(N): time.sleep(max(0,t0+i*60/RPM-time.time())); F.append(W.submit(one,i))
    R=[f.result() for f in F]; json.dump(R,open(out,"w"),indent=1)
    q=lambda v,p:sorted(v)[min(len(v)-1,int(len(v)*p))]; f=[r["first"] for r in R]; g=[min(r["first"],r.get("second",9e9)) for r in R]
    for n,v in(("1回だけ",f),("遅ければもう1つ",g)): print(n,"中央%.2f p90 %.2f p95 %.2f p99 %.2f 最大%.2f 2秒超 %d/%d"%(q(v,.5),q(v,.9),q(v,.95),q(v,.99),max(v),sum(x>2 for x in v),len(v)))
    print([(r["i"],r["id"],round(r["at"]-t0,1),round(r["first"],2),round(r["second"],2),r["think"]) for r in R if "second" in r]); print("合計 $%.4f"%cue.spent())
