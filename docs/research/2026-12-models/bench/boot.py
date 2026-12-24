# 発話単位のブートストラップで、2 つのモデルの読みの CER の差の 95% 区間を出す
import json,sys,subprocess,random
B=sys.argv[1]; random.seed(0)
exec(open(f"{B}/scripts/score.py").read().split("for lab in")[0])
def load(l):
    R=json.load(open(f"{B}/data/result-{l}.json")); r,h=rd([x["ref"] for x in R]),rd([x["hyp"] for x in R])
    return [(dist(a,b),len(a)) for a,b in zip(r,h)]
D={l:load(l) for l in ["j-v1.0","j-v1.5","j-kanaria"]}
for a,b in (("j-v1.0","j-v1.5"),("j-v1.0","j-kanaria"),("j-kanaria","j-v1.5")):
    ds=[]
    for _ in range(4000):
        I=[random.randrange(100) for _ in range(100)]; n=sum(D[a][i][1] for i in I)
        ds.append(100*(sum(D[a][i][0] for i in I)-sum(D[b][i][0] for i in I))/n)
    ds.sort(); print(a,"-",b,f"{ds[100]:+.2f} .. {ds[3899]:+.2f} pt")
