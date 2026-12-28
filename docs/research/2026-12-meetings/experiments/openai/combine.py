# 引数: cases 1段目 2段目 出力。1段目が「資料にありません」のときだけ2段目の答えに替える。待ち時間は1段目の終わり＋2段目の1行目
import json,sys
a=json.load(open(sys.argv[2])); b={r["id"]:r for f in sys.argv[3].split(",") for r in json.load(open(f))["results"]}; n=0
for i,r in enumerate(a["results"]):
    if r["missing"] and not r["none"] and r["id"] in b:
        s=dict(b[r["id"]]); n+=1
        for k in("line","done"): s[k]=r["done"]+s[k]
        s["usd"]=r["usd"]+s["usd"]; a["results"][i]=s
a["options"]["model"]+=" → 2段目 %d件"%n; json.dump(a,open(sys.argv[4],"w"),ensure_ascii=False)
